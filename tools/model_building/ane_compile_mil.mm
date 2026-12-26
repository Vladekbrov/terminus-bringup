// Minimal macOS wrapper around Apple's private ANECompiler.framework
// ANECCompile(), used to compile an ANEC-text `.mil` program into a native
// `.hwx` container for a chosen ANE family (cross-target, no ANE hardware
// needed).  Modelled on sioodmy/gemma4-ane-linux's ane_compile_hwx.mm, but
// takes the MIL path and target arch on the command line and does not require
// a weights file.
//
//   clang++ -O2 -std=c++17 -fobjc-arc ane_compile_mil.mm -framework Foundation -o ane_compile_mil
//   ./ane_compile_mil seed.mil out/zero_h15.hwx h15g
#import <Foundation/Foundation.h>

#include <cstdint>
#include <cstdio>
#include <dlfcn.h>
#include <unistd.h>

typedef unsigned int ANECStatus;
typedef int (*ANECCompileFn)(NSDictionary *options, NSDictionary *flags,
                             void (^callback)(ANECStatus, NSDictionary *));

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc < 4) {
      std::fprintf(stderr, "usage: %s INPUT.mil OUTPUT.hwx TARGET_ARCH\n",
                   argv[0]);
      return 2;
    }
    NSString *milPath = [[NSString stringWithUTF8String:argv[1]]
        stringByStandardizingPath];
    NSString *outPath = [[NSString stringWithUTF8String:argv[2]]
        stringByStandardizingPath];
    NSString *arch = [NSString stringWithUTF8String:argv[3]];

    void *lib = dlopen(
        "/System/Library/PrivateFrameworks/ANECompiler.framework/ANECompiler",
        RTLD_LAZY | RTLD_LOCAL);
    if (!lib) {
      std::fprintf(stderr, "dlopen(ANECompiler) failed: %s\n", dlerror());
      return 2;
    }
    ANECCompileFn anecCompile =
        reinterpret_cast<ANECCompileFn>(dlsym(lib, "ANECCompile"));
    if (!anecCompile) {
      std::fprintf(stderr, "dlsym(ANECCompile) failed: %s\n", dlerror());
      return 2;
    }

    NSFileManager *files = NSFileManager.defaultManager;
    if (![files isReadableFileAtPath:milPath]) {
      std::fprintf(stderr, "cannot read MIL: %s\n", milPath.UTF8String);
      return 2;
    }

    NSString *inDir = [milPath stringByDeletingLastPathComponent];
    NSString *inName = [milPath lastPathComponent];
    NSString *outDir = [outPath stringByDeletingLastPathComponent];
    NSString *outName = [outPath lastPathComponent];

    NSError *dirErr = nil;
    if (![files createDirectoryAtPath:outDir
          withIntermediateDirectories:YES
                           attributes:nil
                                error:&dirErr]) {
      std::fprintf(stderr, "cannot create output dir: %s\n",
                   dirErr.localizedDescription.UTF8String);
      return 2;
    }

    NSString *inPrefix = [inDir hasSuffix:@"/"] ? inDir
                                                : [inDir stringByAppendingString:@"/"];
    NSString *outPrefix = [outDir hasSuffix:@"/"] ? outDir
                                                  : [outDir stringByAppendingString:@"/"];

    NSDictionary *network = @{
      @"NetworkSourceFileName": inName,
      @"NetworkSourcePath": inPrefix,
    };
    NSDictionary *options = @{
      @"InputNetworks": @[ network ],
      @"OutputFilePath": outPrefix,
      @"OutputFileName": outName,
    };
    NSDictionary *flags = @{
      @"TargetArchitecture": arch,
      @"UseExtendedMachoFormat": @YES,
    };

    __block ANECStatus callbackStatus = 0;
    __block bool callbackCalled = false;
    int result = anecCompile(options, flags,
        ^(ANECStatus status, NSDictionary *info) {
          callbackCalled = true;
          callbackStatus = status;
          std::fprintf(stderr, "ANECCompile callback_status=%u info=%s\n",
                       status, info ? info.description.UTF8String : "(null)");
          std::fflush(stderr);
        });
    std::printf("ANECCompile=%d callback_status=%u\n", result, callbackStatus);
    std::fflush(stdout);

    NSString *artifact = outPath;
    for (int attempt = 0; attempt < 600; ++attempt) {
      NSDictionary *attrs = [files attributesOfItemAtPath:artifact error:nil];
      if ([attrs fileSize] > 0) return 0;
      usleep(100000);
    }
    NSArray<NSString *> *contents = [files contentsOfDirectoryAtPath:outDir
                                                               error:nil];
    std::fprintf(stderr, "no artifact within 60s; out dir: %s\n",
                 contents ? contents.description.UTF8String : "(empty)");
    return 1;
  }
}
