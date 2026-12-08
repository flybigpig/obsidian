/*
 * AIDL HAL 接口定义
 *
 * 文件必须放在 <package 路径>/<接口名>.aidl 下：
 *   包名       jelly.hardware.hello_aidl
 *   文件路径   jelly/hardware/hello_aidl/IHello.aidl
 *
 * 与 HIDL 的差别：
 *   - 没有 .hal 文件，也不需要 @1.0 版本后缀（版本由 aidl_interface 的 version 字段管理）
 *   - 不需要 import android.hidl.base@1.0 这类基础接口，AIDL 自带 IBinder/IInterface 支持
 *   - out 参数用方向修饰符 out / inout，HIDL 用 generates / _cb 回调
 */
package jelly.hardware.hello_aidl;

/**
 * 示例：加法 + 读写 /dev/hello 字符设备
 */
interface IHello {
    /** 返回 a + b */
    int additionAidl(int a, int b);

    /** 向驱动写入字符串，返回写入字节数，失败返回 -1 */
    int writeHello(in String name);

    /** 从驱动读取字符串 */
    String readHello();

    /** 演示 out 参数（AIDL 特有，HIDL 需用回调） */
    void addTwoNumbers(in int a, in int b, out int total);
}
