#import <stdio.h>
#import <unistd.h>
#import <sys/stat.h>
#import <sys/mount.h>
#import "stashutils.h"

#define AppsPath @"/Applications/"
#define AppsStash @"/var/stash/appsstash"
#define BinsPath @"/usr/bin/"
#define BinsStash @"/var/stash/usrbin"
#define LibsPath @"/usr/lib/"
#define LibsStash @"/var/stash/usrlib"

// Paths our preinst stashes via Cydia's move.sh
static NSArray *moveShPaths;

unsigned long long directorySize(NSString *path){
	NSFileManager *fm = [NSFileManager defaultManager];
	if (![fm fileExistsAtPath:path])
		return 0;
	unsigned long long total = 0;
	NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:path];
	NSString *file;
	while ((file = [enumerator nextObject])){
		NSString *fullPath = [path stringByAppendingPathComponent:file];
		if (isSymbolicLink(fullPath))
			continue;
		NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
		// Whole allocation blocks: small files take up more than their size
		if (attrs)
			total += ([attrs fileSize] + 4095) / 4096 * 4096;
	}
	return total;
}

bool checkRootSpace(){
	struct statfs sfs;
	if (statfs("/", &sfs) != 0){
		printf("Warning: Unable to check free space on /. Proceeding anyway.\n");
		return true;
	}

	unsigned long long freeBytes = (unsigned long long)sfs.f_bavail * sfs.f_bsize;
	unsigned long long needed = 0;

	needed += directorySize(AppsStash);
	needed += directorySize(BinsStash);
	needed += directorySize(LibsStash);

	// Include our move.sh entries
	NSFileManager *fm = [NSFileManager defaultManager];
	NSArray *entries = [fm contentsOfDirectoryAtPath:@"/var/stash" error:nil];
	for (NSString *entry in entries){
		if (![entry hasSuffix:@".lnk"])
			continue;
		NSString *lnkPath = [@"/var/stash" stringByAppendingPathComponent:entry];
		NSString *origPath = [NSString stringWithContentsOfFile:lnkPath encoding:NSUTF8StringEncoding error:nil];
		if (!origPath || ![moveShPaths containsObject:origPath])
			continue;
		needed += directorySize([lnkPath stringByDeletingPathExtension]);
	}

	if (needed > freeBytes){
		printf("Error: Not enough free space on / to de-stash.\n");
		printf("  Need: %s, Available: %s\n",
			[humanReadableFileSize((double)needed) UTF8String],
			[humanReadableFileSize((double)freeBytes) UTF8String]);
		printf("  Free up space on the root partition before removing this package.\n");
		return false;
	}

	printf("Space check OK: need %s, have %s free on /\n",
		[humanReadableFileSize((double)needed) UTF8String],
		[humanReadableFileSize((double)freeBytes) UTF8String]);
	return true;
}

void deStashApps(){
	NSFileManager *fm = [NSFileManager defaultManager];

	if (![fm fileExistsAtPath:AppsStash])
		return;

	printf("De-stashing apps...\n");

	NSArray *apps = [fm contentsOfDirectoryAtPath:AppsStash error:nil];
	for (NSString *appName in apps){
		NSString *appStash = [AppsStash stringByAppendingPathComponent:appName];
		NSString *appPath = [AppsPath stringByAppendingPathComponent:appName];

		BOOL isDir = NO;
		if (![fm fileExistsAtPath:appStash isDirectory:&isDir] || !isDir)
			continue;
		if (![fm fileExistsAtPath:appPath isDirectory:&isDir] || !isDir)
			continue;

		printf("  %s\n", [appName UTF8String]);

		recoverInterrupted(appPath);
		NSArray *contents = [fm contentsOfDirectoryAtPath:appStash error:nil];
		for (NSString *fileName in contents){
			NSString *stashedPath = [appStash stringByAppendingPathComponent:fileName];
			NSString *origPath = [appPath stringByAppendingPathComponent:fileName];

			// Skip symlinks in the stash dir — back-references to
			// Info.plist and icon files that were never stashed
			if (isSymbolicLink(stashedPath)){
				unlink([stashedPath UTF8String]);
				continue;
			}

			if (isLinkTo(origPath, stashedPath) || ![fm fileExistsAtPath:origPath]){
				// Stashed file/dir (symlink → stash); also covers iOS 10.3+
				// executables that were symlinked instead of loader-replaced
				deStashFile(origPath, stashedPath);
			} else if (isSymbolicLink(origPath)){
				// A link to anything else came from a package update: keep it
				continue;
			} else if (!hasLoaderSignature(origPath)){
				// Not replaced, or updated since: this copy is partial or stale
				deleteFile(stashedPath, 0);
			} else {
				// iOS 9.x-10.2.x: executable was replaced with the loader
				// stub (not a symlink), force-replace with real binary
				struct stat st;
				bool hasStat = stat([origPath UTF8String], &st) == 0;
				if (restoreFile(stashedPath, origPath)){
					// The package's postinst may have made the loader setuid
					if (hasStat && (st.st_mode & (S_ISUID | S_ISGID)) != 0){
						chown([origPath UTF8String], st.st_uid, st.st_gid);
						chmod([origPath UTF8String], st.st_mode & 07777);
					}
					deleteFile(stashedPath, 0);
				}
			}
		}

		// Only remove if all files were successfully de-stashed
		rmdir([appStash UTF8String]);
	}

	rmdir([AppsStash UTF8String]);
}

void deStashDir(NSString *realDir, NSString *stashDir, const char *label){
	NSFileManager *fm = [NSFileManager defaultManager];

	if (![fm fileExistsAtPath:stashDir])
		return;

	printf("De-stashing %s...\n", label);

	NSArray *files = [fm contentsOfDirectoryAtPath:stashDir error:nil];
	for (NSString *fileName in files){
		NSString *stashedPath = [stashDir stringByAppendingPathComponent:fileName];
		NSString *origPath = [realDir stringByAppendingPathComponent:fileName];
		// A link to anything else came from a package update: keep it
		if (isSymbolicLink(origPath) && !isLinkTo(origPath, stashedPath))
			continue;
		deStashFile(origPath, stashedPath);
	}

	rmdir([stashDir UTF8String]);
}

void deStashMoveSh(){
	NSFileManager *fm = [NSFileManager defaultManager];

	if (![fm fileExistsAtPath:@"/var/stash"])
		return;

	NSArray *entries = [fm contentsOfDirectoryAtPath:@"/var/stash" error:nil];
	for (NSString *entry in entries){
		if (![entry hasSuffix:@".lnk"])
			continue;

		NSString *lnkPath = [@"/var/stash" stringByAppendingPathComponent:entry];
		NSString *origPath = [NSString stringWithContentsOfFile:lnkPath encoding:NSUTF8StringEncoding error:nil];

		if (!origPath)
			continue;

		// Only touch entries our preinst created
		if (![moveShPaths containsObject:origPath])
			continue;

		NSString *stashDir = [lnkPath stringByDeletingPathExtension];
		if (![fm fileExistsAtPath:stashDir])
			continue;

		NSString *contentDir = [stashDir stringByAppendingPathComponent:[origPath lastPathComponent]];

		struct stat st;
		bool missing = lstat([origPath UTF8String], &st) != 0;
		// Interrupted right after the directory was put back
		NSString *oldPath = [origPath stringByAppendingString:@".stash-old"];
		if (!missing && !isSymbolicLink(origPath) && isLinkTo(oldPath, contentDir)){
			deleteFile(oldPath, 0);
			deleteFile(stashDir, 0);
			deleteFile(lnkPath, 0);
			continue;
		}
		if ((missing || isLinkTo(origPath, contentDir)) && [fm fileExistsAtPath:contentDir]){
			printf("De-stashing %s...\n", [origPath UTF8String]);
			// dpkg removes /usr/local too if nothing else is in it
			[fm createDirectoryAtPath:[origPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
			// /var is a separate filesystem, so rename() cannot move it back
			if (!restoreFile(contentDir, origPath))
				continue;
			deleteFile(stashDir, 0);
			deleteFile(lnkPath, 0);
		}
	}
}

void restoreFsTab(){
	if (![[NSFileManager defaultManager] fileExistsAtPath:@"/etc/fstab.bak"])
		return;

	printf("Restoring /etc/fstab from backup...\n");
	NSString *bak = [NSString stringWithContentsOfFile:@"/etc/fstab.bak" encoding:NSASCIIStringEncoding error:nil];
	if (!bak || [bak rangeOfString:@" /private/var "].location == NSNotFound)
		return;
	NSString *from = @"/etc/fstab.bak", *to = @"/etc/fstab";
	rename([from UTF8String], [to UTF8String]);
}

int main(int argc, char **argv, char **envp){
	@autoreleasepool {
		// dpkg passes the action as argv[1], and prerm passes check-space
		bool checkOnly = false;
		if (argc >= 2){
			NSString *action = [NSString stringWithUTF8String:argv[1]];
			checkOnly = [action isEqualToString:@"check-space"];
			if (!checkOnly && ![action isEqualToString:@"remove"] && ![action isEqualToString:@"purge"])
				return 0;
		}

		moveShPaths = @[
			@"/Library/PreferenceBundles",
			@"/Library/PreferenceLoader",
			@"/usr/local/bin",
			@"/usr/local/lib",
			@"/usr/share/llvm"
		];

		if (!checkOnly)
			printf("StashUnified: de-stashing files...\n");

		if (!checkRootSpace())
			return 1;
		if (checkOnly)
			return 0;

		deStashApps();
		deStashDir(BinsPath, BinsStash, "binaries");
		deStashDir(LibsPath, LibsStash, "libraries");
		deStashMoveSh();
		restoreFsTab();

		// Clean up /var/stash if empty
		rmdir("/var/stash");

		printf("StashUnified: de-stash complete.\n");
	}
	return 0;
}

// vim:ft=objc
