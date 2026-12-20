#import "CompilerRunner.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <unistd.h>

@implementation CompilerRunner
+ (NSInteger)invoke:(NSString *)symbol
          arguments:(NSArray<NSString *> *)arguments
        diagnostics:(NSURL *)diagnostics {
    // The proof calls the compiler serially on a background queue.
    int logFD = open(diagnostics.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (logFD < 0) return errno;
    int originalError = dup(STDERR_FILENO);
    if (originalError < 0 || dup2(logFD, STDERR_FILENO) < 0) {
        if (originalError >= 0) close(originalError);
        close(logFD);
        return 1;
    }
    close(logFD);

    NSString *bundlePath = [NSBundle.mainBundle.privateFrameworksPath
        stringByAppendingPathComponent:@"XToolCompilerEngine.framework/XToolCompilerEngine"];
    static void *handle;
    if (!handle) handle = dlopen(bundlePath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    int32_t (*run)(int32_t, const char *const *) = handle ? dlsym(handle, symbol.UTF8String) : NULL;
    int32_t status = 1;
    if (run) {
        const char *argv[arguments.count + 1];
        for (NSUInteger i = 0; i < arguments.count; i++) argv[i] = arguments[i].UTF8String;
        argv[arguments.count] = NULL;
        NSDate *started = [NSDate date];
        fprintf(stderr, "Starting %s.\n", symbol.UTF8String);
        fflush(stderr);
        status = run((int32_t)arguments.count, argv);
        fprintf(stderr, "Finished %s: %d after %.1f seconds.\n", symbol.UTF8String, status, -started.timeIntervalSinceNow);
    } else {
        const char *error = dlerror();
        fprintf(stderr, "%s\n", error ?: "The compiler entry point was unavailable.");
    }
    fflush(stderr);
    dup2(originalError, STDERR_FILENO);
    close(originalError);
    return status;
}
@end
