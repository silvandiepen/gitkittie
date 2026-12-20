#import "ProofRunner.h"
#import <ios_system/ios_system.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <unistd.h>

@implementation ProofRunner {
    NSPipe *_terminalInput;
    int _columns;
    int _rows;
    BOOL _active;
    BOOL _cancelRequested;
    void *_registration;
}

// ios_system uses the stable pointer as the session identity. There is one active run.
static const char session[] = "native-codex-proof";

- (instancetype)init {
    if ((self = [super init])) {
        _columns = 80;
        _rows = 24;
    }
    return self;
}

- (void)run:(NSString *)command
         in:(NSURL *)workspace
       home:(NSURL *)home
 acceptsInput:(BOOL)acceptsInput
     output:(void (^)(NSData *))output
 completion:(void (^)(int))completion {
    [self run:command in:workspace home:home acceptsInput:acceptsInput initialInput:nil
       output:output completion:completion];
}

- (void)run:(NSString *)command
         in:(NSURL *)workspace
       home:(NSURL *)home
 acceptsInput:(BOOL)acceptsInput
 initialInput:(NSData * _Nullable)initialInput
     output:(void (^)(NSData *))output
 completion:(void (^)(int))completion {
    if (_active) {
        completion(EBUSY);
        return;
    }
    _active = YES;
    _cancelRequested = NO;
    NSPipe *input = [NSPipe pipe];
    NSPipe *pipe = [NSPipe pipe];
    if (acceptsInput) {
        _terminalInput = input;
        int writer = input.fileHandleForWriting.fileDescriptor;
        fcntl(writer, F_SETNOSIGPIPE, 1);
        fcntl(writer, F_SETFL, O_NONBLOCK);
        if (initialInput.length > 0) {
            if (initialInput.length > PIPE_BUF ||
                write(writer, initialInput.bytes, initialInput.length) != (ssize_t)initialInput.length) {
                _terminalInput = nil;
                _active = NO;
                completion(EIO);
                return;
            }
        }
    } else if (initialInput.length == 0) {
        [input.fileHandleForWriting closeFile];
    }

    // Drain in order. Only report completion after all bytes have reached the terminal.
    dispatch_group_t work = dispatch_group_create();
    __block int status = 1;
    dispatch_queue_t workers = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_group_async(work, workers, ^{
        int reader = pipe.fileHandleForReading.fileDescriptor;
        unsigned char buffer[4096];
        ssize_t count;
        while ((count = read(reader, buffer, sizeof(buffer))) != 0) {
            if (count < 0) {
                if (errno == EINTR) continue;
                break;
            }
            @autoreleasepool {
                NSData *chunk = [NSData dataWithBytes:buffer length:(NSUInteger)count];
                dispatch_sync(dispatch_get_main_queue(), ^{ output(chunk); });
            }
        }
    });
    if (!acceptsInput && initialInput.length > 0) {
        dispatch_group_async(work, workers, ^{
            NSFileHandle *handle = input.fileHandleForWriting;
            int writer = handle.fileDescriptor;
            fcntl(writer, F_SETNOSIGPIPE, 1);
            const unsigned char *bytes = initialInput.bytes;
            NSUInteger remaining = initialInput.length;
            while (remaining > 0) {
                ssize_t count = write(writer, bytes, remaining);
                if (count < 0 && errno == EINTR) continue;
                if (count <= 0) break;
                bytes += count;
                remaining -= (NSUInteger)count;
            }
            [handle closeFile];
        });
    }
    dispatch_group_async(work, workers, ^{
        status = [self execute:command in:workspace home:home input:input output:pipe];
        if (!acceptsInput && initialInput.length > 0) [input.fileHandleForReading closeFile];
        [pipe.fileHandleForWriting closeFile];
    });
    dispatch_group_notify(work, dispatch_get_main_queue(), ^{
        self->_active = NO;
        self->_terminalInput = nil;
        completion(status);
    });
}

- (int)execute:(NSString *)command
            in:(NSURL *)workspace
          home:(NSURL *)home
         input:(NSPipe *)input
        output:(NSPipe *)output {
    int commandInput = dup(input.fileHandleForReading.fileDescriptor);
    int commandOutput = dup(output.fileHandleForWriting.fileDescriptor);
    FILE *stdinFile = commandInput < 0 ? NULL : fdopen(commandInput, "r");
    FILE *stdoutFile = commandOutput < 0 ? NULL : fdopen(commandOutput, "w");
    if (!stdinFile || !stdoutFile) {
        if (stdinFile) fclose(stdinFile);
        else if (commandInput >= 0) close(commandInput);
        if (stdoutFile) fclose(stdoutFile);
        else if (commandOutput >= 0) close(commandOutput);
        return EIO;
    }
    void *registration = NULL;
    int error = ashell_register_owned_streams(stdinFile, stdoutFile, stdoutFile, &registration);
    if (error) {
        fclose(stdinFile);
        fclose(stdoutFile);
        return error;
    }
    setvbuf(stdoutFile, NULL, _IONBF, 0);
    static dispatch_once_t configure;
    static int configurationError;
    dispatch_once(&configure, ^{
        initializeEnvironment();
        NSString *certs = [NSBundle.mainBundle pathForResource:@"cacert" ofType:@"pem"];
        if (!certs) {
            configurationError = ENOENT;
        } else if (access(certs.fileSystemRepresentation, R_OK) != 0 ||
                   setenv("SSL_CERT_FILE", certs.fileSystemRepresentation, 1) != 0) {
            configurationError = errno;
        }
        // Codex's TLS client reads the process environment from its Rust runtime thread.
    });
    if (configurationError) {
        fprintf(stdoutFile, "Cannot configure the bundled CA certificates: %s\n", strerror(configurationError));
        ashell_unregister_owned_streams(&registration);
        fclose(stdoutFile);
        fclose(stdinFile);
        return configurationError;
    }
    int previousDirectory = open(".", O_RDONLY);
    ios_switchSession(session);
    ios_setContext(session);
    thread_stdin = NULL;
    thread_stdout = NULL;
    thread_stderr = NULL;
    thread_context = NULL;
    ios_setStreams(stdinFile, stdoutFile, stdoutFile);
    ios_settty(stdinFile);
    ios_setDirectoryURL(workspace);
    dispatch_sync(dispatch_get_main_queue(), ^{
        self->_registration = registration;
        if (self->_cancelRequested) ashell_cancel_owned_streams(registration);
        ios_setWindowSize(self->_columns, self->_rows, session);
    });
    pid_t pid = ios_fork();
    ios_setenv("CODEX_HOME", home.fileSystemRepresentation, 1);
    ios_setenv("TERM", "xterm-256color", 1);
    ios_system(command.UTF8String);
    ios_waitpid(pid);
    int status = ios_getCommandStatus();
    ashell_wait_owned_streams(registration);
    ios_releaseThreadId(pid);
    dispatch_sync(dispatch_get_main_queue(), ^{ self->_registration = NULL; });
    ashell_unregister_owned_streams(&registration);
    ios_closeSession(session);
    thread_stdin = NULL;
    thread_stdout = NULL;
    thread_stderr = NULL;
    thread_context = NULL;
    if (previousDirectory >= 0) {
        fchdir(previousDirectory);
        close(previousDirectory);
    }
    fclose(stdoutFile);
    fclose(stdinFile);
    return status;
}

- (void)cancel {
    _cancelRequested = YES;
    if (_registration) ashell_cancel_owned_streams(_registration);
}

- (void)send:(NSData *)data {
    if (!_registration || data.length > PIPE_BUF) return;
    int fd = _terminalInput.fileHandleForWriting.fileDescriptor;
    ssize_t written = write(fd, data.bytes, data.length);
    if (written != (ssize_t)data.length) {
        NSLog(@"Native Codex Proof input buffer full or closed");
    }
}

- (void)resizeColumns:(int)columns rows:(int)rows {
    _columns = columns;
    _rows = rows;
    if (_registration) ios_setWindowSize(columns, rows, session);
}
@end
