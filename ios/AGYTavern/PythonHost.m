#include "PythonHost.h"

#include <Python.h>
#include <stdlib.h>
#import <dispatch/dispatch.h>

NSString *const PythonHostErrorDomain = @"PythonHostErrorDomain";

/// Ensures the embedded interpreter is created only once.
static dispatch_once_t _pythonInitOnce;
/// YES once the interpreter finished initializing successfully.
static BOOL _pythonReady = NO;

static NSError *HostError(NSString *message)
{
    NSString *safeMessage = message.length > 0 ? message : @"Unknown Python host error";
    NSDictionary *userInfo = @{ NSLocalizedDescriptionKey: safeMessage };
    return [NSError errorWithDomain:PythonHostErrorDomain code:-1 userInfo:userInfo];
}

/// Bootstrap the embedded Python interpreter once.
///
/// Mirrors the Python-Apple-support iOS testbed bootstrap:
///   * UTF-8 mode is enabled before pre-initialization;
///   * stdio buffering and bytecode writes are disabled (the signed app bundle
///     is read-only);
///   * ``config.home`` points at ``<resourcePath>/python``, where
///     ``build_ios_runtime.sh`` installs the standard library;
///   * ``app/`` and ``app_packages/`` are then added to ``sys.path``.
static void BootstrapPython(NSString *resourcePath)
{
    dispatch_once(&_pythonInitOnce, ^{
        @try {
            PyPreConfig preconfig;
            PyPreConfig_InitPythonConfig(&preconfig);
            preconfig.utf8_mode = 1;

            PyStatus status = Py_PreInitialize(&preconfig);
            if (PyStatus_Exception(status)) {
                NSLog(@"AGYTavern Python pre-initialization failed: %s",
                      status.err_msg ? status.err_msg : "unknown error");
                return;
            }

            PyConfig config;
            PyConfig_InitPythonConfig(&config);
            config.buffered_stdio = 0;
            config.write_bytecode = 0;
            // Python is initialized on a background queue; signal handlers are
            // only safe on the main thread and are unnecessary for a loopback HTTP server.
            config.install_signal_handlers = 0;
            config.use_environment = 0;
            config.parse_argv = 0;
            config.site_import = 1;

            NSString *pythonHome = [resourcePath stringByAppendingPathComponent:@"python"];
            wchar_t *wHome = Py_DecodeLocale(pythonHome.UTF8String, NULL);
            if (!wHome) {
                NSLog(@"AGYTavern Python bootstrap failed: cannot decode PYTHONHOME");
                PyConfig_Clear(&config);
                return;
            }
            status = PyConfig_SetString(&config, &config.home, wHome);
            PyMem_RawFree(wHome);
            if (PyStatus_Exception(status)) {
                NSLog(@"AGYTavern Python bootstrap failed: cannot set home: %s",
                      status.err_msg ? status.err_msg : "unknown error");
                PyConfig_Clear(&config);
                return;
            }

            setenv("PYTHONHOME", pythonHome.fileSystemRepresentation, 1);

            status = Py_InitializeFromConfig(&config);
            if (PyStatus_Exception(status)) {
                NSLog(@"AGYTavern Python bootstrap failed: %s",
                      status.err_msg ? status.err_msg : "Py_InitializeFromConfig failed");
                PyConfig_Clear(&config);
                return;
            }
            PyConfig_Clear(&config);
            _pythonReady = YES;
        } @catch (NSException *exception) {
            NSLog(@"AGYTavern Python bootstrap exception: %@", exception.reason);
        }
    });
}

/// Insert a directory into the interpreter's ``sys.path`` (duplicates ignored).
/// Caller must hold the GIL.
static void AddToSysPath(NSString *path)
{
    if (path.length == 0) {
        return;
    }
    PyObject *sysModule = PyImport_ImportModule("sys");
    if (!sysModule) {
        PyErr_Clear();
        return;
    }
    PyObject *sysPath = PyObject_GetAttrString(sysModule, "path");
    Py_DECREF(sysModule);
    if (!sysPath) {
        PyErr_Clear();
        return;
    }
    PyObject *entry = PyUnicode_FromString(path.UTF8String);
    if (entry) {
        int contains = PySequence_Contains(sysPath, entry);
        if (contains == 0) {
            PyList_Insert(sysPath, 0, entry);
        }
        PyErr_Clear();
        Py_DECREF(entry);
    } else {
        PyErr_Clear();
    }
    Py_DECREF(sysPath);
}

/// Turn the current Python error indicator into a readable NSString.
/// Clears the error indicator.
static NSString *PythonErrorDescription(void)
{
    PyObject *excType = NULL;
    PyObject *excValue = NULL;
    PyObject *excTrace = NULL;
    PyErr_Fetch(&excType, &excValue, &excTrace);

    if (!excType && !excValue) {
        return @"Unknown Python exception";
    }
    PyErr_NormalizeException(&excType, &excValue, &excTrace);

    NSString *message = nil;
    if (excValue) {
        PyObject *strValue = PyObject_Str(excValue);
        if (strValue) {
            const char *utf = PyUnicode_AsUTF8(strValue);
            if (utf) {
                message = [NSString stringWithUTF8String:utf];
            }
            Py_DECREF(strValue);
        }
    }
    if (!message && excType) {
        PyObject *name = PyObject_GetAttrString(excType, "__name__");
        if (name) {
            const char *utf = PyUnicode_AsUTF8(name);
            if (utf) {
                message = [NSString stringWithUTF8String:utf];
            }
            Py_DECREF(name);
        }
    }

    Py_XDECREF(excType);
    Py_XDECREF(excValue);
    Py_XDECREF(excTrace);
    PyErr_Clear();
    return message ?: @"Python exception";
}

/// Import ``ios_entry`` and call ``start_server(data_root, resource_path, preferred_port)``.
/// Caller must hold the GIL. Returns the bound port, or -1 with ``outError`` set.
static int StartServerLocked(NSString *resourcePath,
                             NSString *dataRoot,
                             int preferredPort,
                             NSError **outError)
{
    AddToSysPath([resourcePath stringByAppendingPathComponent:@"app"]);
    AddToSysPath([resourcePath stringByAppendingPathComponent:@"app_packages"]);

    PyObject *entry = PyImport_ImportModule("ios_entry");
    if (!entry) {
        if (outError) {
            *outError = HostError([NSString stringWithFormat:
                @"Cannot import ios_entry: %@", PythonErrorDescription()]);
        }
        return -1;
    }

    PyObject *startFn = PyObject_GetAttrString(entry, "start_server");
    Py_DECREF(entry);
    if (!startFn || !PyCallable_Check(startFn)) {
        Py_XDECREF(startFn);
        if (outError) {
            *outError = HostError(@"ios_entry.start_server is not callable");
        }
        return -1;
    }

    PyObject *pyDataRoot = PyUnicode_FromString(dataRoot.UTF8String);
    PyObject *pyResourcePath = PyUnicode_FromString(resourcePath.UTF8String);
    PyObject *pyPreferredPort = PyLong_FromLong(preferredPort);
    if (!pyDataRoot || !pyResourcePath || !pyPreferredPort) {
        Py_XDECREF(pyDataRoot);
        Py_XDECREF(pyResourcePath);
        Py_XDECREF(pyPreferredPort);
        Py_DECREF(startFn);
        if (outError) {
            *outError = HostError([NSString stringWithFormat:
                @"Cannot build start_server arguments: %@", PythonErrorDescription()]);
        }
        return -1;
    }

    PyObject *args = PyTuple_Pack(3, pyDataRoot, pyResourcePath, pyPreferredPort);
    Py_DECREF(pyDataRoot);
    Py_DECREF(pyResourcePath);
    Py_DECREF(pyPreferredPort);
    if (!args) {
        Py_DECREF(startFn);
        if (outError) {
            *outError = HostError([NSString stringWithFormat:
                @"Cannot build start_server argument tuple: %@", PythonErrorDescription()]);
        }
        return -1;
    }

    PyObject *result = PyObject_CallObject(startFn, args);
    Py_DECREF(args);
    Py_DECREF(startFn);
    if (!result) {
        if (outError) {
            *outError = HostError([NSString stringWithFormat:
                @"start_server failed: %@", PythonErrorDescription()]);
        }
        return -1;
    }

    if (!PyLong_Check(result)) {
        Py_DECREF(result);
        if (outError) {
            *outError = HostError(@"start_server returned a non-integer result");
        }
        return -1;
    }

    long value = PyLong_AsLong(result);
    Py_DECREF(result);
    if (value == -1 && PyErr_Occurred()) {
        if (outError) {
            *outError = HostError([NSString stringWithFormat:
                @"start_server returned an invalid port: %@", PythonErrorDescription()]);
        }
        return -1;
    }
    if (value <= 0 || value > 65535) {
        if (outError) {
            *outError = HostError([NSString stringWithFormat:
                @"start_server returned an out-of-range port: %ld", value]);
        }
        return -1;
    }
    return (int)value;
}

@implementation PythonHost

+ (int)startServerWithResourcePath:(NSString *)resourcePath
                          dataRoot:(NSString *)dataRoot
                     preferredPort:(int)preferredPort
                      errorMessage:(NSString *_Nullable *_Nullable)errorMessage
{
    NSError *outError = nil;
    int port = -1;

    @try {
        BootstrapPython(resourcePath);
        if (!_pythonReady) {
            outError = HostError(@"Embedded Python interpreter failed to initialize");
        } else {
            PyGILState_STATE gstate = PyGILState_Ensure();
            @try {
                port = StartServerLocked(resourcePath, dataRoot, preferredPort, &outError);
            } @catch (NSException *exception) {
                port = -1;
                outError = HostError([NSString stringWithFormat:@"Exception: %@", exception.reason]);
            }
            PyGILState_Release(gstate);
        }
    } @catch (NSException *exception) {
        port = -1;
        outError = HostError([NSString stringWithFormat:@"Exception: %@", exception.reason]);
    }

    if (outError && errorMessage) {
        *errorMessage = outError.localizedDescription ?: @"Python host failed to start";
    }
    return port;
}

+ (void)stopServer
{
    if (!_pythonReady) {
        return;
    }

    PyGILState_STATE gstate = PyGILState_Ensure();
    @try {
        PyObject *entry = PyImport_ImportModule("ios_entry");
        if (!entry) {
            PyErr_Clear();
        } else {
            PyObject *stopFn = PyObject_GetAttrString(entry, "stop_server");
            Py_DECREF(entry);
            if (stopFn && PyCallable_Check(stopFn)) {
                PyObject *result = PyObject_CallNoArgs(stopFn);
                Py_XDECREF(result);
            }
            Py_XDECREF(stopFn);
            if (PyErr_Occurred()) {
                PyErr_Clear();
            }
        }
    } @catch (NSException *exception) {
        NSLog(@"AGYTavern stopServer exception: %@", exception.reason);
    }
    PyGILState_Release(gstate);
}

@end