/*
 * AIDL HAL 实现（NDK backend）
 *
 * 注意：
 *   1. AIDL 的 C++ 实现用 BnHello 继承（NDK 风格：libbinder_ndk + ndk::SpAIBinder）
 *   2. HIDL 是 Return<T> / Void() / _cb 回调；AIDL 是直接返回值 + ScopedAStatus + out 参数
 *   3. HIDL 的 hidl_string -> AIDL 的 std::string
 */

#pragma once

#include <aidl/jelly/hardware/hello_aidl/BnHello.h>

namespace aidl::jelly::hardware::hello_aidl {

class Hello : public BnHello {
  public:
    ndk::ScopedAStatus additionAidl(int32_t a, int32_t b, int32_t* _aidl_return) override;
    ndk::ScopedAStatus writeHello(const std::string& name, int32_t* _aidl_return) override;
    ndk::ScopedAStatus readHello(std::string* _aidl_return) override;
    ndk::ScopedAStatus addTwoNumbers(int32_t a, int32_t b, int32_t* total) override;

  private:
    static constexpr const char* kDevicePath = "/dev/hello";
};

}  // namespace aidl::jelly::hardware::hello_aidl
