#ifndef PythonHost_h
#define PythonHost_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Error domain for the embedded Python runtime.
extern NSString *const PythonHostErrorDomain;

/// Low-level bridge between the Swift app layer and the embedded Python
/// runtime. All Python work happens inside the embedded interpreter; this
/// class owns the one-time interpreter bootstrap and forwards start/stop
/// requests to ``ios_entry``.
@interface PythonHost : NSObject

/// Initialize the embedded Python interpreter and start the AGY-Tavern
/// local HTTP server.
///
/// The call is thread safe and idempotent: a second call while a server is
/// already running returns the active port without re-initializing anything.
///
/// @param resourcePath Read-only bundle resource directory containing
///        ``app/``, ``app_packages/`` and ``agy_tavern/`` assets.
/// @param dataRoot Writable directory used for user data and seeded assets;
///        the host layer is responsible for creating it beforehand.
/// @param preferredPort First loopback port to try; the server scans upward
///        for the first free port if busy.
/// @param errorMessage On failure, filled with a descriptive message.
/// @return The bound port on success, or ``-1`` on failure.
+ (int)startServerWithResourcePath:(NSString *)resourcePath
                          dataRoot:(NSString *)dataRoot
                     preferredPort:(int)preferredPort
                      errorMessage:(NSString *_Nullable *_Nullable)errorMessage;

/// Stop the running server. Idempotent: calling when nothing is running is a
/// no-op, and it is safe to call from any thread.
+ (void)stopServer;

@end

NS_ASSUME_NONNULL_END

#endif /* PythonHost_h */
