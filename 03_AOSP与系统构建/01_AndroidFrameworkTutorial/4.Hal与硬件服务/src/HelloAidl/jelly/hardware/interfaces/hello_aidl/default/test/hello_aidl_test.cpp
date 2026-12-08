/*
 * AIDL HAL 客户端测试
 *
 * HIDL: IHello::getService()
 * AIDL: AServiceManager_waitForService("<包名>.<接口>/<实例>")
 */

#include <android-base/logging.h>
#include <android/binder_manager.h>

#include <aidl/jelly/hardware/hello_aidl/IHello.h>

using aidl::jelly::hardware::hello_aidl::IHello;

int main() {
    const std::string instance = std::string(IHello::descriptor) + "/default";

    std::shared_ptr<IHello> hello = IHello::fromBinder(
            ndk::SpAIBinder(AServiceManager_waitForService(instance.c_str())));
    if (hello == nullptr) {
        LOG(ERROR) << "failed to get " << instance;
        return -1;
    }
    LOG(INFO) << "success to get " << instance;

    int32_t total = 0;
    if (!hello->additionAidl(3, 4, &total).isOk()) {
        LOG(ERROR) << "additionAidl failed";
    } else {
        LOG(INFO) << "3 + 4 = " << total;
    }

    int32_t written = 0;
    hello->writeHello("hello-aidl", &written);
    LOG(INFO) << "writeHello -> " << written;

    std::string content;
    hello->readHello(&content);
    LOG(INFO) << "readHello -> " << content;

    int32_t sum = 0;
    hello->addTwoNumbers(10, 20, &sum);
    LOG(INFO) << "addTwoNumbers -> " << sum;

    return 0;
}
