#import "SigningRuntimeProbe.h"
#import <Python/Python.h>
#import <ios_system/ios_system.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netdb.h>

typedef NSString * _Nullable (^SigningChallenge)(NSString *);

static PyObject *requestAnswer(PyObject *context, PyObject *request) {
    SigningChallenge challenge = (__bridge SigningChallenge)PyCapsule_GetPointer(context, "GitKittie.SigningChallenge");
    const char *json = PyUnicode_AsUTF8(request);
    if (!challenge || !json) return NULL;
    NSString *answer = challenge([NSString stringWithUTF8String:json]);
    return answer ? PyUnicode_FromString(answer.UTF8String) : Py_NewRef(Py_None);
}

static PyMethodDef challengeMethod = {"request_answer", requestAnswer, METH_O, NULL};

@implementation SigningRuntimeProbe

+ (NSString *)check:(NSURL *)ipa {
    return [self run:@[ipa.path] module:"gitkittie_signing_probe" function:"check" challenge:nil];
}

+ (NSString *)checkDeviceRoute:(NSURL *)ipa {
    return [self run:@[ipa.path] module:"gitkittie_signing_probe" function:"check_device_route" challenge:nil];
}

static BOOL configureSigningTrust(void) {
    NSURL *ca = [NSBundle.mainBundle URLForResource:@"cacert" withExtension:@"pem"];
    return ca && setenv("SSL_CERT_FILE", ca.fileSystemRepresentation, 1) == 0;
}

+ (NSString *)checkAppleConnection:(NSURL *)ipa {
    if (!configureSigningTrust()) return @"Apple TLS certificate configuration failed.";
    return [self run:@[ipa.path] module:"gitkittie_apple_account" function:"check_connection" challenge:nil];
}

+ (NSString *)signInWithEmail:(NSString *)email password:(NSString *)password
                stateDirectory:(NSURL *)stateDirectory challenge:(SigningChallenge)challenge {
    if (!configureSigningTrust()) {
        return @"Could not configure trusted certificates for Apple Account sign-in.";
    }
    return [self run:@[email, password, stateDirectory.path] module:"gitkittie_apple_account"
             function:"sign_in" challenge:challenge];
}

+ (NSString *)refreshAuthorization:(NSString *)authorization stateDirectory:(NSURL *)stateDirectory {
    if (!configureSigningTrust()) return @"Apple TLS certificate configuration failed.";
    return [self run:@[stateDirectory.path, authorization] module:"gitkittie_device_setup"
             function:"refresh_authorization" challenge:nil];
}

+ (NSString *)pairingStatusInStateDirectory:(NSURL *)stateDirectory {
    return [self run:@[stateDirectory.path] module:"gitkittie_device_setup" function:"paired" challenge:nil];
}

static NSString *numericAddress(const struct sockaddr *address) {
    if (!address) return nil;
    char host[NI_MAXHOST];
    if (getnameinfo(address, address->sa_len, host, sizeof(host), NULL, 0, NI_NUMERICHOST) != 0) return nil;
    return [NSString stringWithUTF8String:host];
}

static NSString *pairingInterfaces(void) {
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) != 0) return nil;
    NSMutableDictionary<NSString *, NSMutableString *> *rows = [NSMutableDictionary dictionary];
    for (struct ifaddrs *entry = interfaces; entry; entry = entry->ifa_next) {
        const struct sockaddr *address = entry->ifa_addr;
        if (!(entry->ifa_flags & IFF_UP) || !address) continue;
        if (address->sa_family != AF_INET && address->sa_family != AF_INET6) continue;
        NSString *host = numericAddress(address);
        if (!host) continue;
        NSString *name = [NSString stringWithUTF8String:entry->ifa_name];
        if (!rows[name]) {
            rows[name] = [NSMutableString stringWithFormat:@"%@: flags=%x<UP>\n", name, entry->ifa_flags];
        }
        if (address->sa_family == AF_INET) {
            NSString *mask = numericAddress(entry->ifa_netmask);
            if (mask) [rows[name] appendFormat:@"\tinet %@ netmask %@\n", host, mask];
        } else {
            [rows[name] appendFormat:@"\tinet6 %@\n", host];
        }
    }
    freeifaddrs(interfaces);
    return [rows.allValues componentsJoinedByString:@""];
}

+ (NSString *)pairDeviceInStateDirectory:(NSURL *)stateDirectory event:(SigningChallenge)event {
    NSString *interfaces = pairingInterfaces();
    if (interfaces.length == 0) return @"Could not read the iPhone’s network interfaces. Check Wi-Fi and try again.";
    return [self run:@[stateDirectory.path, interfaces] module:"gitkittie_device_setup" function:"pair" challenge:event];
}

+ (NSString *)installProject:(NSURL *)ipa stateDirectory:(NSURL *)stateDirectory
               authorization:(NSString *)authorization event:(SigningChallenge)event {
    if (!configureSigningTrust()) return @"Apple TLS certificate configuration failed.";
    return [self run:@[ipa.path, stateDirectory.path, authorization] module:"gitkittie_device_setup"
             function:"sign_and_install" challenge:event];
}

+ (NSString *)run:(NSArray<NSString *> *)arguments module:(const char *)module
          function:(const char *)function challenge:(SigningChallenge _Nullable)challenge {
    // The embedded CPython loader caches the APPDIR environment pointer.
    // Keep this value stable across interpreter restarts in this process.
    static dispatch_once_t configureAppDirectory;
    static BOOL hasAppDirectory;
    dispatch_once(&configureAppDirectory, ^{
        const char *bundlePath = NSBundle.mainBundle.bundleURL.fileSystemRepresentation;
        const char *existingPath = getenv("APPDIR");
        hasAppDirectory = (existingPath && strcmp(existingPath, bundlePath) == 0) ||
                          setenv("APPDIR", bundlePath, 1) == 0;
    });
    if (!hasAppDirectory) {
        return @"Could not set the embedded framework directory.";
    }
    FILE *previousInput = thread_stdin;
    FILE *previousOutput = thread_stdout;
    FILE *previousError = thread_stderr;
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    NSString *result = [self checkInCurrentThread:arguments module:module function:function challenge:challenge];
    thread_stdin = previousInput;
    thread_stdout = previousOutput;
    thread_stderr = previousError;
    return result;
}

+ (NSString *)checkInCurrentThread:(NSArray<NSString *> *)values module:(const char *)moduleName
                          function:(const char *)functionName challenge:(SigningChallenge _Nullable)challenge {
    NSURL *runtime = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"SigningRuntime" isDirectory:YES];
    NSURL *stdlib = [runtime URLByAppendingPathComponent:@"lib/python3.13" isDirectory:YES];
    NSURL *encodings = [stdlib URLByAppendingPathComponent:@"encodings/__init__.py"];
    if (![NSFileManager.defaultManager fileExistsAtPath:encodings.path]) {
        return @"The Python standard library is missing.";
    }
    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.write_bytecode = 0;
    config.parse_argv = 0;
    config.module_search_paths_set = 1;
    char *arguments[] = {"python3"};
    PyStatus status = PyConfig_SetBytesArgv(&config, 1, arguments);
    if (!PyStatus_Exception(status)) {
        status = PyConfig_SetBytesString(&config, &config.program_name, arguments[0]);
    }
    if (!PyStatus_Exception(status)) {
        status = PyConfig_SetBytesString(&config, &config.executable,
                                        NSBundle.mainBundle.executableURL.fileSystemRepresentation);
    }
    NSArray<NSString *> *paths = @[stdlib.path, [stdlib.path stringByAppendingPathComponent:@"lib-dynload"],
                                   [stdlib.path stringByAppendingPathComponent:@"site-packages"], runtime.path];
    for (NSString *path in paths) {
        if (PyStatus_Exception(status)) break;
        wchar_t *wide = Py_DecodeLocale(path.fileSystemRepresentation, NULL);
        if (!wide) {
            status = PyStatus_NoMemory();
            break;
        }
        status = PyWideStringList_Append(&config.module_search_paths, wide);
        PyMem_RawFree(wide);
        if (PyStatus_Exception(status)) break;
    }
    if (!PyStatus_Exception(status)) {
        status = PyConfig_SetBytesString(&config, &config.home, runtime.fileSystemRepresentation);
    }
    if (!PyStatus_Exception(status)) {
        const char *home = getenv("PYTHONHOME");
        NSString *previousHome = home ? [NSString stringWithUTF8String:home] : nil;
        if (setenv("PYTHONHOME", runtime.fileSystemRepresentation, 1)) {
            PyConfig_Clear(&config);
            return @"Could not set the bundled Python home.";
        }
        status = Py_InitializeFromConfig(&config);
        if (previousHome) {
            setenv("PYTHONHOME", previousHome.UTF8String, 1);
        } else {
            unsetenv("PYTHONHOME");
        }
    }
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) {
        return [NSString stringWithFormat:@"Could not start Python. %s", status.err_msg ?: "Unknown error"];
    }
    NSString *result;
    PyObject *module = PyImport_ImportModule(moduleName);
    PyObject *function = module ? PyObject_GetAttrString(module, functionName) : NULL;
    PyObject *argumentsTuple = function ? PyTuple_New(values.count + (challenge ? 1 : 0)) : NULL;
    BOOL ready = argumentsTuple != NULL;
    for (NSUInteger i = 0; ready && i < values.count; i++) {
        PyObject *argument = PyUnicode_FromString(values[i].UTF8String);
        if (argument) PyTuple_SET_ITEM(argumentsTuple, i, argument);
        else ready = NO;
    }
    if (ready && challenge) {
        PyObject *context = PyCapsule_New((__bridge void *)challenge, "GitKittie.SigningChallenge", NULL);
        PyObject *callback = context ? PyCFunction_New(&challengeMethod, context) : NULL;
        Py_XDECREF(context);
        if (callback) PyTuple_SET_ITEM(argumentsTuple, values.count, callback);
        else ready = NO;
    }
    PyObject *value = ready ? PyObject_CallObject(function, argumentsTuple) : NULL;
    if (value) {
        const char *message = PyUnicode_AsUTF8(value);
        result = message ? [NSString stringWithUTF8String:message] : @"Invalid signing probe result.";
    } else {
        PyObject *error = PyErr_GetRaisedException();
        PyObject *details = error ? PyObject_Str(error) : NULL;
        const char *message = details ? PyUnicode_AsUTF8(details) : NULL;
        result = [NSString stringWithFormat:@"%s", message ?: "Unknown error"];
        Py_XDECREF(details);
        Py_XDECREF(error);
    }
    Py_XDECREF(value);
    Py_XDECREF(argumentsTuple);
    Py_XDECREF(function);
    Py_XDECREF(module);
    Py_FinalizeEx();
    return result;
}

@end
