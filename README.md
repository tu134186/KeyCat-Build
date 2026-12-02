# KeyCat 键盘猫

在键盘上方叠一只会自动敲键、溅黄色墨点的小黑猫。**只是画面效果**：不拦截触摸、不读取你输入的内容，打字速度不受影响。

- 适用：iOS 15 ~ 16.x，roothide / rootless 越狱
- 生效范围：所有用键盘的 App（微信输入法、搜狗、百度、系统键盘都行）
- 版本：0.1.1

## 安装

1. 用 Filza / Sileo 安装 `KeyCat-0.1.deb`
2. 装完 respring（或在 Sileo 里点重启桌面）
3. 随便打开一个能打字的 App（微信聊天框就行），键盘弹出时猫会从右上角冒出来敲键盘

## 验证

```sh
ls -l /Library/MobileSubstrate/DynamicLibraries/KeyCat.dylib
ls -l /Library/MobileSubstrate/DynamicLibraries/KeyCat.dylib.roothidepatch
```

两条都存在就说明文件到位了。看不到猫 = 注入没生效，把上面两条的输出发我。

## 卸载

```sh
dpkg -r com.minis.keycat
```
然后 respring。

## 目前的样子

- 黑猫趴在键盘上沿，两条小腿垂进键盘
- 手里拿一根黑色细棍，每 0.25~0.7 秒往随机键位戳一下
- 戳中溅 3~5 个黄色墨点，1.1 秒淡出
- 表情会变：正常圆眼 / 开心 ^^ / 用力 >< / 眨眼，每 2.4~4.6 秒眨一次
- 猫的位置/大小可以用偏好调（域名 `com.minis.keycat`）：
  - `posXFrac` 猫中心在键盘宽度的位置，默认 0.185（靠左）
  - `posY` 猫身体中线距键盘顶多少 pt，默认 128（坐在工具栏那一行）
  - `size` 缩放，0.55~1.45，默认 0.85

## 限制（0.1 版）

- 只在竖屏位置正确，横屏没适配
- 不能真的跟着你打的键走（键盘扩展里的按键事件拿不到），是自动按节奏敲
- 没有设置面板，开关靠偏好文件 `com.minis.keycat` 的 `enabled` 键

## 代码结构

```
Tweak.xm                 全部逻辑：绘图 + 动画 + 悬浮窗 + 键盘通知
KeyCat.plist             MobileSubstrate 注入过滤（com.apple.UIKit = 所有 App）
layout/DEBIAN/postinst   roothide 补 .roothidepatch 标记（绝不 rm 任何 dylib）
.github/workflows/       macOS runner 编译出 deb
```
