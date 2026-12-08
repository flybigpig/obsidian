/*
 * AIDL HAL 服务入口
 *
 * 与 HIDL 的差别：
 *   - registerAsService() -> AServiceManager_addService()
 *   - configureRpcThreadpool/joinRpcThreadpool -> ABinderProcess_setThreadPoolMaxThreadCount/joinThreadPool
 */

#include <android-base/logging.h>
#include <android/binder_manager.h>
#include <android/binder_process.h>

#include "Hello.h"

using aidl::jelly::hardware::hello_aidl::Hello;

int main() {
    LOG(INFO) << "jelly.hardware.hello_aidl service is starting...";

    // 启动 binder 线程池
    ABinderProcess_setThreadPoolMaxThreadCount(4);
    ABinderProcess_startThreadPool();

    std::shared_ptr<Hello> hello = ndk::SharedRefBase::make<Hello>();
    const std::string instance = std::string(Hello::descriptor) + "/default";

    binder_status_t ret = AServiceManager_addService(hello->asBinder().get(), instance.c_str());
    if (ret != STATUS_OK) {
        LOG(ERROR) << "Failed to register " << instance << ", status=" << ret;
        return 1;
    }

    LOG(INFO) << "Registered " << instance;

    ABinderProcess_joinThreadPool();
    return 0;
}
