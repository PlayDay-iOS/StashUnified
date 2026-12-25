#import <stdio.h>
#import <unistd.h>
#import <getopt.h>
#import <spawn.h>
#import <dlfcn.h>
#import <sys/stat.h>
#import <sys/mount.h>
#import <fcntl.h>
#import <objc/runtime.h>

@interface NSTask : NSObject
- (void)setLaunchPath:(NSString *)launchPath;
- (void)setArguments:(NSArray *)arguments;
- (void)setStandardOutput:(NSPipe *)output;
- (void)setStandardError:(NSPipe *)output;
- (void)launch;
@end

BOOL isSymbolicLink(NSString *path){
	struct stat buf;
	if (lstat([path UTF8String], &buf) < 0)
		return false;
	return S_ISLNK(buf.st_mode);
}

bool isExecutable(NSString *path)
{
    struct stat st;

    if (stat([path UTF8String], &st) < 0)
        return false;
    if ((st.st_mode & S_IEXEC) != 0)
        return true;
    return false;
}

extern char **environ;

int run_cmd(const char *cmd, const char **argv)
{
    pid_t pid;
    int status;
    status = posix_spawn(&pid, cmd, NULL, NULL, (char * const *)argv, environ);
    if (status == 0) {
        if (waitpid(pid, &status, 0) != -1) {
            return status;
        } else {
            return -1;
        }
    } else {
        return -1;
    }
}

NSString *outputFromCommand(NSString *command, NSArray *arguments){
	NSTask *task = [[NSTask alloc] init];
	[task setLaunchPath:command];
	[task setArguments:arguments];
	NSPipe *pipe = [NSPipe pipe];
	[task setStandardOutput:pipe];
	NSPipe *pipeError = [NSPipe pipe];
	[task setStandardError:pipeError];
	NSFileHandle *fileHandle = [pipe fileHandleForReading];
	[task launch];
	NSData *data = [fileHandle readDataToEndOfFile];
	[fileHandle closeFile];
	[[pipeError fileHandleForReading] closeFile];
	return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

bool copyFile(NSString *origPath, NSString *newPath){
	const char *cpArgv[] = {"cp","-Rp",[origPath UTF8String], [newPath UTF8String], NULL};
	if (run_cmd("/bin/cp", cpArgv) != 0){
		printf("Error: Unable to copy %s!\n",[origPath UTF8String]);
		return false;
	}
	return true;
}

bool deleteFile(NSString *path, int required){
	const char *rmArgv[] = {"rm","-rf", [path UTF8String], NULL};
	if (run_cmd("/bin/rm", rmArgv) != 0){
		if (required == 1)
			printf("Error: Unable to delete %s!\n",[path UTF8String]);
		return false;
	}
	return true;
}

bool linkFile(NSString *target, NSString *linkName){
	const char *lnArgv[] = {"ln","-s", [target UTF8String], [linkName UTF8String], NULL};
	if (run_cmd("/bin/ln", lnArgv) != 0){
		return false;
	}
	return true;
}

static void flushFile(NSString *path, bool media){
	int fd = open([path UTF8String], O_RDONLY);
	if (fd < 0)
		return;
	if (media)
		fcntl(fd, F_FULLFSYNC);
	else
		fsync(fd);
	close(fd);
}

// Get a copy onto the disk before the original is replaced. / and /var have
// separate journals, so a crash could otherwise keep the rename and lose the data.
void flushCopy(NSString *path){
	BOOL isDirectory = NO;
	NSFileManager *fm = [NSFileManager defaultManager];
	if ([fm fileExistsAtPath:path isDirectory:&isDirectory] && isDirectory){
		for (NSString *file in [fm enumeratorAtPath:path]){
			NSString *filePath = [path stringByAppendingPathComponent:file];
			if (!isSymbolicLink(filePath))
				flushFile(filePath, false);
		}
	}
	flushFile(path, true);
}

NSString *humanReadableFileSize(double convertedValue){
	int multiplyFactor = 0;
	NSArray *tokens = [NSArray arrayWithObjects:@"bytes",@"KB",@"MB",@"GB",@"TB",@"PB", @"EB", @"ZB", @"YB",nil];

	while (convertedValue > 1024) {
		convertedValue /= 1024;
		multiplyFactor++;
	}

	return [NSString stringWithFormat:@"%4.2f %@",convertedValue, [tokens objectAtIndex:multiplyFactor]];
}

bool stashFile(NSString *origPath, NSString *stashPath){
	if ([[NSFileManager defaultManager] fileExistsAtPath:stashPath]){
		if (!deleteFile(stashPath, 1))
			return false;
	}

	if (!copyFile(origPath, stashPath)){
		deleteFile(stashPath, 0);
		return false;
	}

	// Verify copy integrity for regular files (guards against partial writes
	// on nearly-full filesystems — the exact scenario stashing targets)
	{
		struct stat origSt, stashSt;
		if (stat([origPath UTF8String], &origSt) == 0 &&
		    !S_ISDIR(origSt.st_mode) &&
		    stat([stashPath UTF8String], &stashSt) == 0 &&
		    origSt.st_size != stashSt.st_size) {
			printf("Error: Size mismatch after copy for %s (%lld != %lld)\n",
				[origPath UTF8String], (long long)origSt.st_size, (long long)stashSt.st_size);
			deleteFile(stashPath, 0);
			return false;
		}
	}

	flushCopy(stashPath);

	// Atomic stash: create symlink at temp path, then rename over original.
	// This avoids any window where the original path doesn't resolve.
	NSString *tempLink = [origPath stringByAppendingString:@".stash-tmp"];

	// Clean up leftover from a previous failed run
	if ([[NSFileManager defaultManager] fileExistsAtPath:tempLink])
		deleteFile(tempLink, 0);

	if (!linkFile(stashPath, tempLink)){
		return false;
	}

	BOOL isDirectory = NO;
	[[NSFileManager defaultManager] fileExistsAtPath:origPath isDirectory:&isDirectory];

	if (!isDirectory) {
		// Regular file: rename() atomically replaces file with symlink
		if (rename([tempLink UTF8String], [origPath UTF8String]) != 0) {
			printf("Error: Atomic rename failed for %s\n", [origPath UTF8String]);
			deleteFile(tempLink, 0);
			return false;
		}
	} else {
		// Directory: can't rename a symlink over a directory, so rename
		// the directory away first, then place the symlink.
		NSString *oldPath = [origPath stringByAppendingString:@".stash-old"];
		if ([[NSFileManager defaultManager] fileExistsAtPath:oldPath])
			deleteFile(oldPath, 0);

		if (rename([origPath UTF8String], [oldPath UTF8String]) != 0) {
			printf("Error: Rename-away failed for %s\n", [origPath UTF8String]);
			deleteFile(tempLink, 0);
			return false;
		}
		if (rename([tempLink UTF8String], [origPath UTF8String]) != 0) {
			printf("Error: Rename-in failed for %s\n", [origPath UTF8String]);
			// Restore the original directory
			rename([oldPath UTF8String], [origPath UTF8String]);
			deleteFile(tempLink, 0);
			return false;
		}
		deleteFile(oldPath, 0);
	}
	return true;
}

// Copy ownership and mode from the stashed file onto the symlink itself.
// HFS+ on iOS honours symlink metadata for some access checks.
bool copyPermissions(NSString *linkPath, NSString *stashPath){
	if (![[NSFileManager defaultManager] fileExistsAtPath:linkPath])
		return false;
	if (![[NSFileManager defaultManager] fileExistsAtPath:stashPath])
		return false;

	struct stat st;
	if (stat([stashPath UTF8String], &st) < 0)
        return false;
    lchown([linkPath UTF8String], st.st_uid, st.st_gid);
    lchmod([linkPath UTF8String],st.st_mode);
    return true;
}

bool varHasNosuid(){
	struct statfs sfs;
	if (statfs("/private/var", &sfs) != 0)
		return true;
	return (sfs.f_flags & MNT_NOSUID) != 0;
}

bool isSetuidOrSetgid(NSString *path){
	struct stat st;
	if (stat([path UTF8String], &st) != 0)
		return false;
	return (st.st_mode & (S_ISUID | S_ISGID)) != 0;
}

// Also looks inside directories, without following links
bool containsSetuidOrSetgid(NSString *path){
	struct stat st;
	if (lstat([path UTF8String], &st) != 0)
		return false;
	if (S_ISREG(st.st_mode))
		return (st.st_mode & (S_ISUID | S_ISGID)) != 0;
	if (S_ISDIR(st.st_mode)){
		for (NSString *file in [[NSFileManager defaultManager] enumeratorAtPath:path]){
			if (lstat([[path stringByAppendingPathComponent:file] UTF8String], &st) == 0
					&& S_ISREG(st.st_mode) && (st.st_mode & (S_ISUID | S_ISGID)) != 0)
				return true;
		}
	}
	return false;
}

bool fileNameIsOk(NSString *fileName){
	if (!fileName)
		return false;
	if ([fileName isEqualToString:@""])
		return false;
	if ([fileName isEqualToString:[fileName lastPathComponent]])
		return true;
	return false;
}

// Put a copy of stashPath at origPath. The copy is complete before origPath is
// touched, so a failure leaves origPath as it was.
bool restoreFile(NSString *stashPath, NSString *origPath){
	NSString *tempPath = [origPath stringByAppendingString:@".stash-tmp"];
	deleteFile(tempPath, 0);

	if (!copyFile(stashPath, tempPath)){
		deleteFile(tempPath, 0);
		return false;
	}

	flushCopy(tempPath);

	// rename() cannot replace a symlink with a directory
	BOOL isDirectory = NO;
	[[NSFileManager defaultManager] fileExistsAtPath:tempPath isDirectory:&isDirectory];
	// Keep the link until the swap is done, so recoverInterrupted() can put it back
	NSString *oldPath = [origPath stringByAppendingString:@".stash-old"];
	bool swapLink = isDirectory && isSymbolicLink(origPath);
	if (swapLink)
		rename([origPath UTF8String], [oldPath UTF8String]);

	if (rename([tempPath UTF8String], [origPath UTF8String]) != 0){
		printf("Error: Unable to restore %s!\n",[origPath UTF8String]);
		if (swapLink)
			rename([oldPath UTF8String], [origPath UTF8String]);
		deleteFile(tempPath, 0);
		return false;
	}
	if (isSymbolicLink(oldPath))
		unlink([oldPath UTF8String]);
	// The caller may delete the stashed copy next
	flushFile(origPath, true);
	return true;
}

bool deStashFile(NSString *origPath, NSString *stashPath){
	if ([[NSFileManager defaultManager] fileExistsAtPath:origPath]){
		if (!isSymbolicLink(origPath))
			return true;
	}
	if (![[NSFileManager defaultManager] fileExistsAtPath:stashPath])
		return false;

	if (!restoreFile(stashPath, origPath))
		return false;

	if (!deleteFile(stashPath, 0)){
		printf("Warning: Unable to delete %s! Will be removed on next run.\n",[stashPath UTF8String]);
	}
	return true;
}

// Check if a binary is the loader stub by searching for the embedded signature.
// The loader is tiny (< 64KB); any larger file is the real app executable.
#import "../loader/signature.h"

bool hasLoaderSignature(NSString *path){
	struct stat st;
	if (stat([path UTF8String], &st) != 0 || st.st_size > 65536)
		return false;

	NSData *data = [NSData dataWithContentsOfFile:path];
	if (!data)
		return false;

	static const char sig_bytes[] = LOADER_SIGNATURE;
	NSData *sig = [NSData dataWithBytesNoCopy:(void *)sig_bytes
	                                   length:sizeof(sig_bytes) - 1
	                             freeWhenDone:NO];
	return [data rangeOfData:sig options:0 range:NSMakeRange(0, [data length])].location != NSNotFound;
}

// Undo a directory swap that was interrupted between its two renames.
void recoverInterrupted(NSString *dir){
	NSFileManager *fm = [NSFileManager defaultManager];
	for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]){
		NSString *path = [dir stringByAppendingPathComponent:name];
		if ([name hasSuffix:@".stash-old"]){
			NSString *orig = [path substringToIndex:[path length] - 10];
			struct stat st;
			if (lstat([orig UTF8String], &st) != 0)
				rename([path UTF8String], [orig UTF8String]);
			else
				deleteFile(path, 0);
		} else if ([name hasSuffix:@".stash-tmp"])
			deleteFile(path, 0);
	}
}

bool isLinkTo(NSString *path, NSString *target){
	char buf[1024];
	ssize_t length = readlink([path UTF8String], buf, sizeof(buf) - 1);
	if (length < 0)
		return false;
	buf[length] = 0;
	return [target isEqualToString:[NSString stringWithUTF8String:buf]];
}
