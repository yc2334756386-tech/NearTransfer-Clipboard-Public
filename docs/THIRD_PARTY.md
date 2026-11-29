# Windows 第三方组件

Windows 运行包使用未修改的动态 Qt/PySide6 库，位于 `_internal`，可以用 ABI 兼容的自行构建库替换。没有禁止为调试这些库的修改而进行逆向工程。近传源码和构建脚本随源码包提供；可安装相同依赖后运行 `python tools/build_windows.py` 重新打包。

| 组件 | 许可 / 上游源码 |
|---|---|
| Qt 6.12.0 / PySide6 Essentials / Shiboken6 | LGPL 3.0 路线；https://code.qt.io/cgit/qt/qtbase.git/ 与 https://code.qt.io/cgit/pyside/pyside-setup.git/；对应 v6.12.0 标签 |
| Python | PSF；https://github.com/python/cpython |
| cryptography / cffi | Apache-2.0 / BSD / MIT，见附带许可；https://github.com/pyca/cryptography 与 https://foss.heptapod.net/pypy/cffi |
| zeroconf | LGPL-2.1-or-later；https://github.com/python-zeroconf/python-zeroconf |
| psutil / ifaddr | BSD / MIT；https://github.com/giampaolo/psutil 与 https://github.com/pydron/ifaddr |
| PyInstaller 启动器 | GPL 与特殊分发例外，见 COPYING；https://github.com/pyinstaller/pyinstaller |

实际依赖版本见 `build-info.json`。发行包 `LICENSES` 保留安装依赖中的原始许可证以及 Qt LGPL/GPL 文本。动态库的第三方组成与版权说明见 Qt 上游对应版本源码，Qt 第三方代码清单：https://doc.qt.io/qt-6/licenses-used-in-qt.html 。
