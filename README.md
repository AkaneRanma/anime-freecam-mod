[English](README_EN.md) | 中文

FreeCam — 某个动漫风格游戏的自由相机解锁 Mod
==============================================

> **纯 AI 编写提示**：本项目的代码与文档完全由 AI 编写，仅供学习与娱乐使用；使用前请自行评估风险。

给第三人称动漫风格游戏加一把可自由移动的镜头。
纯客户端 Mod，不修改游戏文件本体。

依赖 UE4SS（Lua 脚本环境）。本项目测试使用的 UE4SS fork：
https://github.com/Yoshino-Loli/RE-UE4SS-SNOWBREAK

安装
----
1. 确认游戏已安装 UE4SS，存在目录：
   <游戏目录>\Game\Binaries\Win64\ue4ss\Mods\
2. 把 FreeCam 文件夹整个放进上面的 Mods 目录，最终结构：
   ...\ue4ss\Mods\FreeCam\Scripts\main.lua
   ...\ue4ss\Mods\FreeCam\FreeCamInput.exe
3. 打开 ...\ue4ss\Mods\mods.txt，添加一行：
   FreeCam : 1
4. 正常启动游戏，按 F6 开启/关闭自由视角。

按键
----

| 按键 | 功能 |
|---|---|
| `F6` | 开 / 关自由视角（默认关） |
| `W` / `S` | 前进 / 后退 |
| `A` / `D` | 左右平移 |
| `Q` / `E` | 下降 / 上升 |
| `Shift` | 加速（约 6 倍） |
| `Ctrl` | 慢速模式（移动速度 × 0.25） |
| `空格` | 切换全局时间停止：场景/角色/特效冻结，自由相机仍可移动；互动语音同步暂停/恢复，不暂停 BGM；F6 关闭时自动恢复 |
| `方向键 ↑↓←→` | 俯仰 / 转向 |
| `鼠标` | 转向（3D 场景走游戏输入 hook；UI/演出场景读 `FreeCamInput.exe` 光标增量） |
| `手柄右摇杆` | 转向（左/右 = 转向，上/下 = 俯仰；死区 `STICK_DEAD`） |

可调参数（Scripts/main.lua 顶部，改完存盘重进游戏）
--------------------------------------------------
  SPEED              = 350    水平移动速度（单位/秒）
  SPEED_FAST         = 2000   Shift 加速
  VSPEED             = 70     Q/E 垂直速度
  VSPEED_FAST        = 450    Shift 垂直加速
  SLOW_FACTOR        = 0.25   Ctrl 慢速倍率
  MOUSE_SENS         = 0.12   鼠标每像素旋转角度（度）
  STICK_TURN         = 2.4    右摇杆满偏转：弧度/秒
  STICK_DEAD         = 0.15   右摇杆死区
  TIME_STOP_DILATION = 0.0001 时间停止时的全局 TimeDilation

输入助手（FreeCamInput.exe）
---------------------------
- 轮询前台 Game.exe 的光标增量和 XInput 手柄右摇杆，写入同目录 input.txt。
- 自由视角开启期间 Lua 写 active.txt=1，光标贴近游戏窗口边缘会自动拉回窗口中心，
  可以一直向同一侧转视角，不会卡在屏幕边缘。
- 互动/演出场景不产生游戏内置的视角旋转输入（鼠标是 UI 光标），
  这时由助手把光标位移映射成视角旋转。
- 自由视角开启时对存活/新启动的 LevelSequencePlayer 调用 SetDisableCameraCuts(true)，
  并在 SetViewTarget / SetViewTargetWithBlend 的 post-hook 里把 ViewTarget 抢回自由相机；
  关闭 F6 时恢复。
- main.lua 加载时自动启动助手（互斥锁保证单实例）；游戏退出后助手自行结束。
- 不需要助手时删掉 FreeCamInput.exe 即可：3D 场景的键鼠/手柄仍可用，
  UI/演出场景的鼠标旋转和右摇杆会失效。

语音暂停与日志路径
------------------
- FreeCamInput.exe 从游戏进程的 WwiseSystemManager+0x560 读取活跃 playingID 集合，
  同时读取游戏日志中的 UVoiceManager::Play 行，把「时间戳|事件名|playingID」写入 voice_map.txt。
- 默认从 Game.exe 命令行参数 -userdir=... 推导日志路径：
  <userdir>\Saved\Logs\Game.log，并写入 voice_log_resolved.txt。
- 如果启动器没有传 -userdir，可在 FreeCam 目录新建 voice_log_path.txt，
  第一行写 Game.log 的完整路径。
- 时间停止时通过 UWwiseLibrary 的
  PauseOnPlayingID(InPlayingID, InTransitionDuration) /
  ResumeOnPlayingID(InPlayingID, InTransitionDuration)
  暂停/恢复互动语音，只影响语音，不碰背景音乐；参数传满两个。
- Wwise 偏移量（WwiseManagerGlobalRva / WwiseActiveSetOffset）按测试版本写死，
  换游戏版本后如果 voice_active.txt 一直是空，需要更新这两个常量并重新编译。

源码编译
--------
FreeCamInput.cs 使用 .NET Framework 4.x csc：
  csc /nologo /target:winexe /optimize+ /platform:x64 /r:System.Management.dll /out:FreeCamInput.exe FreeCamInput.cs

运行后生成的临时文件
--------------------
input.txt、active.txt、voice_map.txt、voice_active.txt、voice_log_resolved.txt
均可随时删除，下次启动自动重建。

卸载
----
删除 ue4ss\Mods\FreeCam 整个目录，并从 ue4ss\Mods\mods.txt 移除 FreeCam 那一行。
