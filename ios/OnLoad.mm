
#import <Foundation/Foundation.h>
#import <ReactCommon/CxxTurboModuleUtils.h>

@interface OnLoad : NSObject
@end

@implementation OnLoad

+ (void)load {
    NSLog(@"🔴 OnLoad +load called");
  facebook::react::registerCxxModuleToGlobalModuleMap(
      std::string("OPSQLite"),
      [&](std::shared_ptr<facebook::react::CallInvoker> jsInvoker) {
          NSLog(@"🔴 registerCxxModuleToGlobalModuleMap called");
          jsInvoker->invokeAsync([](facebook::jsi::Runtime &runtime) {
              NSLog(@"🔴 jsInvoker->invokeAsync called");
              NSLog(@"🔴 runtime: %p", &runtime);
                       });
          return nil;
      });
}

@end
