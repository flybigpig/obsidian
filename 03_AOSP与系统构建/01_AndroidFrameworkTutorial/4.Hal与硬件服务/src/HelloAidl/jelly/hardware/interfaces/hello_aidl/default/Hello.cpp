/*
 * AIDL HAL 实现（NDK backend）
 */

#include "Hello.h"

#include <fcntl.h>
#include <unistd.h>

#include <android-base/logging.h>
#include <cstring>

namespace aidl::jelly::hardware::hello_aidl {

namespace {
constexpr size_t kBufSize = 100;
}  // namespace

ndk::ScopedAStatus Hello::additionAidl(int32_t a, int32_t b, int32_t* _aidl_return) {
    LOG(INFO) << "additionAidl called: a=" << a << ", b=" << b;
    *_aidl_return = a + b;
    return ndk::ScopedAStatus::ok();
}

ndk::ScopedAStatus Hello::writeHello(const std::string& name, int32_t* _aidl_return) {
    LOG(INFO) << "writeHello called: " << name;

    int fd = open(kDevicePath, O_RDWR);
    if (fd == -1) {
        LOG(ERROR) << "can not open " << kDevicePath << ": " << strerror(errno);
        *_aidl_return = -1;
        // 没有权限时驱动层拒绝（EACCES），通常是 SELinux AVC 拒绝
        return ndk::ScopedAStatus::ok();
    }

    ssize_t ret = ::write(fd, name.c_str(), name.size());
    close(fd);

    *_aidl_return = static_cast<int32_t>(ret);
    return ndk::ScopedAStatus::ok();
}

ndk::ScopedAStatus Hello::readHello(std::string* _aidl_return) {
    LOG(INFO) << "readHello called";

    int fd = open(kDevicePath, O_RDONLY);
    if (fd == -1) {
        LOG(ERROR) << "can not open " << kDevicePath << ": " << strerror(errno);
        *_aidl_return = "";
        return ndk::ScopedAStatus::ok();
    }

    char buf[kBufSize + 1] = {0};
    ssize_t ret = ::read(fd, buf, kBufSize);
    close(fd);

    *_aidl_return = (ret > 0) ? std::string(buf, ret) : std::string();
    return ndk::ScopedAStatus::ok();
}

ndk::ScopedAStatus Hello::addTwoNumbers(int32_t a, int32_t b, int32_t* total) {
    // out 参数在 AIDL 里直接赋值
    *total = a + b;
    return ndk::ScopedAStatus::ok();
}

}  // namespace aidl::jelly::hardware::hello_aidl
