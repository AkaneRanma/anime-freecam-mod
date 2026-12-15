using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Management;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// FreeCam 输入助手：
// 轮询鼠标光标增量与 XInput 右摇杆，把累计值写入同目录 input.txt：
//   totalDx totalDy rightX rightY   （rightX/rightY 为 -1000..1000）
// 只在 Game.exe 位于前台时累计；由 FreeCam 的 main.lua 读取。
static class FreeCamInput
{
    [StructLayout(LayoutKind.Sequential)]
    struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct XINPUT_GAMEPAD
    {
        public ushort wButtons;
        public byte bLeftTrigger;
        public byte bRightTrigger;
        public short sThumbLX;
        public short sThumbLY;
        public short sThumbRX;
        public short sThumbRY;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct XINPUT_STATE
    {
        public uint dwPacketNumber;
        public XINPUT_GAMEPAD Gamepad;
    }

    [DllImport("user32.dll")]
    static extern bool GetCursorPos(out POINT lpPoint);

    [DllImport("user32.dll")]
    static extern bool SetCursorPos(int X, int Y);

    [DllImport("user32.dll")]
    static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("xinput1_4.dll")]
    static extern uint XInputGetState(uint dwUserIndex, out XINPUT_STATE pState);

    static bool xinputOk = true;

    // 读取游戏内 WwiseSystemManager+0x560 的活跃 AkPlayingID 集合（TSet），
    // 结合 Game.log 的 UVoiceManager::Play 行，记录每次语音对应的 playingID。
    class AudioTracker
    {
        const long WwiseManagerGlobalRva = 0x76502E8;
        const int WwiseActiveSetOffset = 0x560;
        string voiceLogPath = null;

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool ReadProcessMemory(IntPtr hProcess, IntPtr lpBaseAddress, byte[] lpBuffer, int nSize, out IntPtr lpNumberOfBytesRead);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool CloseHandle(IntPtr hObject);

        readonly string dir;
        IntPtr processHandle = IntPtr.Zero;
        long moduleBase = 0;
        readonly Dictionary<int, long> firstSeen = new Dictionary<int, long>();
        readonly List<KeyValuePair<int, long>> history = new List<KeyValuePair<int, long>>();
        FileStream logStream = null;
        readonly byte[] logBytes = new byte[8192];
        readonly StringBuilder lineBuf = new StringBuilder();
        string pendingName = null;
        string pendingStamp = "";
        long pendingTime = 0;
        long nextActiveWrite = 0;
        string activeLast = "";
        long nextLogPoll = 0;
        readonly Stopwatch clock = Stopwatch.StartNew();

        public AudioTracker(string dir)
        {
            this.dir = dir;
            try
            {
                File.WriteAllText(Path.Combine(dir, "voice_map.txt"), "");
            }
            catch
            {
            }
        }

        public void Attach(Process game)
        {
            Detach();
            try
            {
                processHandle = OpenProcess(0x0410, false, game.Id);
                if (processHandle == IntPtr.Zero)
                    return;
                moduleBase = game.MainModule.BaseAddress.ToInt64();
                voiceLogPath = ResolveVoiceLogPath(game);
                try
                {
                    File.WriteAllText(Path.Combine(dir, "voice_log_resolved.txt"), voiceLogPath ?? "");
                }
                catch
                {
                }
                firstSeen.Clear();
                history.Clear();
                pendingName = null;
                pendingStamp = "";
                lineBuf.Length = 0;
                logStream = null;
                try
                {
                    File.WriteAllText(Path.Combine(dir, "voice_map.txt"), "");
                }
                catch
                {
                }
            }
            catch
            {
                Detach();
            }
        }

        public void Detach()
        {
            if (logStream != null)
            {
                try
                {
                    logStream.Close();
                }
                catch
                {
                }
                logStream = null;
            }
            if (processHandle != IntPtr.Zero)
            {
                try
                {
                    CloseHandle(processHandle);
                }
                catch
                {
                }
                processHandle = IntPtr.Zero;
            }
            moduleBase = 0;
            voiceLogPath = null;
            firstSeen.Clear();
            history.Clear();
            pendingName = null;
        }

        string ResolveVoiceLogPath(Process game)
        {
            try
            {
                string overrideFile = Path.Combine(dir, "voice_log_path.txt");
                if (File.Exists(overrideFile))
                {
                    string custom = File.ReadAllText(overrideFile).Trim().Trim('\r', '\n', '"');
                    if (custom.Length > 0)
                        return custom;
                }
            }
            catch
            {
            }

            string commandLine = null;
            try
            {
                string query = "SELECT CommandLine FROM Win32_Process WHERE ProcessId = " +
                    game.Id.ToString(CultureInfo.InvariantCulture);
                using (ManagementObjectSearcher searcher = new ManagementObjectSearcher(query))
                {
                    foreach (ManagementObject mo in searcher.Get())
                    {
                        commandLine = mo["CommandLine"] as string;
                        break;
                    }
                }
            }
            catch
            {
            }
            if (!string.IsNullOrEmpty(commandLine))
            {
                int idx = commandLine.IndexOf("-userdir", StringComparison.OrdinalIgnoreCase);
                if (idx >= 0)
                {
                    int eq = commandLine.IndexOf('=', idx + 8);
                    if (eq > 0)
                    {
                        int p = eq + 1;
                        while (p < commandLine.Length && commandLine[p] == ' ')
                            p++;
                        string userDir = null;
                        if (p < commandLine.Length && commandLine[p] == '"')
                        {
                            p++;
                            int q = commandLine.IndexOf('"', p);
                            if (q > p)
                                userDir = commandLine.Substring(p, q - p);
                        }
                        else
                        {
                            int q = p;
                            while (q < commandLine.Length && commandLine[q] != ' ' && commandLine[q] != '\t' && commandLine[q] != '"')
                                q++;
                            if (q > p)
                                userDir = commandLine.Substring(p, q - p);
                        }
                        if (!string.IsNullOrEmpty(userDir))
                        {
                            try
                            {
                                return Path.Combine(userDir, "Saved", "Logs", "Game.log");
                            }
                            catch
                            {
                            }
                        }
                    }
                }
            }

            try
            {
                string exeDir = Path.GetDirectoryName(game.MainModule.FileName);
                string[] rels = new string[]
                {
                    "Saved/Logs/Game.log",
                    "../../../Saved/Logs/Game.log",
                    "../../../../Saved/Logs/Game.log",
                };
                for (int i = 0; i < rels.Length; i++)
                {
                    string p = Path.GetFullPath(Path.Combine(exeDir, rels[i]));
                    if (File.Exists(p))
                        return p;
                }
            }
            catch
            {
            }
            return null;
        }

        bool ReadMemory(long addr, byte[] buf, int count)
        {
            if (processHandle == IntPtr.Zero || addr <= 0)
                return false;
            IntPtr got;
            if (!ReadProcessMemory(processHandle, new IntPtr(addr), buf, count, out got))
                return false;
            return got.ToInt64() == count;
        }

        List<int> ReadActiveIds()
        {
            byte[] b8 = new byte[8];
            if (!ReadMemory(moduleBase + WwiseManagerGlobalRva, b8, 8))
                return null;
            long mgr = BitConverter.ToInt64(b8, 0);
            if (mgr < 0x10000)
                return null;

            long setAddr = mgr + WwiseActiveSetOffset;
            byte[] hdr = new byte[0x50];
            if (!ReadMemory(setAddr, hdr, hdr.Length))
                return null;
            long dataPtr = BitConverter.ToInt64(hdr, 0);
            int slots = BitConverter.ToInt32(hdr, 8);
            long hashPtr = BitConverter.ToInt64(hdr, 0x40);
            int hashSize = BitConverter.ToInt32(hdr, 0x48);
            if (hashPtr == 0)
                hashPtr = setAddr + 0x38;
            List<int> ids = new List<int>();
            if (hashSize <= 0 || hashSize > 65536 || dataPtr < 0x10000 || slots < 0 || slots > 1000000)
                return ids;

            byte[] hashBuf = new byte[hashSize * 4];
            if (!ReadMemory(hashPtr, hashBuf, hashBuf.Length))
                return null;
            byte[] elem = new byte[12];
            HashSet<int> seen = new HashSet<int>();
            for (int b = 0; b < hashSize; b++)
            {
                int idx = BitConverter.ToInt32(hashBuf, b * 4);
                int guard = 0;
                while (idx != -1 && guard++ < 256)
                {
                    if (idx < 0 || idx > 1000000 || !seen.Add(idx))
                        break;
                    if (!ReadMemory(dataPtr + (long)idx * 12, elem, 12))
                        break;
                    int val = BitConverter.ToInt32(elem, 0);
                    int next = BitConverter.ToInt32(elem, 4);
                    if (val > 0 && !ids.Contains(val))
                        ids.Add(val);
                    idx = next;
                }
            }
            ids.Sort();
            return ids;
        }

        void PollLog(long now)
        {
            if (logStream == null)
            {
                try
                {
                    if (!string.IsNullOrEmpty(voiceLogPath) && File.Exists(voiceLogPath))
                    {
                        logStream = new FileStream(voiceLogPath, FileMode.Open, FileAccess.Read,
                            FileShare.ReadWrite | FileShare.Delete);
                        logStream.Seek(logStream.Length, SeekOrigin.Begin);
                    }
                }
                catch
                {
                    logStream = null;
                }
                return;
            }
            try
            {
                if (logStream.Length < logStream.Position)
                    logStream.Seek(0, SeekOrigin.Begin);
                int n;
                while ((n = logStream.Read(logBytes, 0, logBytes.Length)) > 0)
                {
                    lineBuf.Append(Encoding.UTF8.GetString(logBytes, 0, n));
                }
                string all = lineBuf.ToString();
                int start = 0;
                for (;;)
                {
                    int nl = all.IndexOf('\n', start);
                    if (nl < 0)
                        break;
                    string line = all.Substring(start, nl - start).TrimEnd('\r');
                    start = nl + 1;
                    HandleLogLine(line, now);
                }
                lineBuf.Length = 0;
                if (start < all.Length)
                    lineBuf.Append(all.Substring(start));
                if (lineBuf.Length > 32768)
                    lineBuf.Remove(0, lineBuf.Length - 8192);
            }
            catch
            {
                try
                {
                    logStream.Close();
                }
                catch
                {
                }
                logStream = null;
            }
        }

        static string ExtractStamp(string line)
        {
            int a = line.IndexOf('[');
            if (a < 0)
                return "";
            int b = line.IndexOf(']', a);
            if (b <= a)
                return "";
            return line.Substring(a + 1, b - a - 1);
        }

        void HandleLogLine(string line, long now)
        {
            const string mark = "UVoiceManager::Play \"";
            int i = line.IndexOf(mark, StringComparison.Ordinal);
            if (i < 0)
                return;
            int s = i + mark.Length;
            int e = line.IndexOf('"', s);
            if (e < 0)
                return;
            string name = line.Substring(s, e - s);
            string lower = name.ToLowerInvariant();
            if (!(lower.StartsWith("play_vo", StringComparison.Ordinal) || lower.IndexOf("_vo_", StringComparison.Ordinal) >= 0))
                return;
            if (pendingName != null)
                FinalizePending();
            pendingName = name;
            pendingStamp = ExtractStamp(line);
            pendingTime = now;
        }

        void FinalizePending()
        {
            if (pendingName == null)
                return;
            long lo = pendingTime - 150;
            long hi = pendingTime + 300;
            List<int> cand = new List<int>();
            for (int i = 0; i < history.Count; i++)
            {
                KeyValuePair<int, long> kv = history[i];
                if (kv.Value >= lo && kv.Value <= hi && !cand.Contains(kv.Key))
                    cand.Add(kv.Key);
            }
            if (cand.Count > 0)
            {
                cand.Sort();
                StringBuilder ids = new StringBuilder();
                for (int i = 0; i < cand.Count; i++)
                {
                    if (i > 0)
                        ids.Append(',');
                    ids.Append(cand[i]);
                }
                string line = pendingTime.ToString(CultureInfo.InvariantCulture) + "|" +
                    pendingStamp + "|" + pendingName + "|" + ids.ToString() + "\n";
                try
                {
                    File.AppendAllText(Path.Combine(dir, "voice_map.txt"), line);
                }
                catch
                {
                }
            }
            pendingName = null;
            pendingStamp = "";
        }

        public void Update()
        {
            if (processHandle == IntPtr.Zero)
                return;
            long now = clock.ElapsedMilliseconds;
            List<int> active = ReadActiveIds();
            if (active != null)
            {
                HashSet<int> cur = new HashSet<int>(active);
                for (int i = 0; i < active.Count; i++)
                {
                    int id = active[i];
                    if (!firstSeen.ContainsKey(id))
                    {
                        firstSeen[id] = now;
                        history.Add(new KeyValuePair<int, long>(id, now));
                    }
                }
                List<int> gone = new List<int>();
                foreach (int id in firstSeen.Keys)
                {
                    if (!cur.Contains(id))
                        gone.Add(id);
                }
                for (int i = 0; i < gone.Count; i++)
                    firstSeen.Remove(gone[i]);
                if (history.Count > 2000)
                    history.RemoveRange(0, history.Count - 2000);
                if (now >= nextActiveWrite)
                {
                    nextActiveWrite = now + 250;
                    StringBuilder sb = new StringBuilder();
                    for (int i = 0; i < active.Count; i++)
                    {
                        if (i > 0)
                            sb.Append(' ');
                        sb.Append(active[i]);
                    }
                    string text = sb.ToString();
                    if (text != activeLast)
                    {
                        activeLast = text;
                        try
                        {
                            File.WriteAllText(Path.Combine(dir, "voice_active.txt"), text + "\n");
                        }
                        catch
                        {
                        }
                    }
                }
            }
            if (now >= nextLogPoll)
            {
                nextLogPoll = now + 16;
                PollLog(now);
            }
            if (pendingName != null && now - pendingTime >= 150)
                FinalizePending();
        }
    }

    static void Main()
    {
        bool created;
        using (Mutex mutex = new Mutex(true, "Local\\FreeCamInputSingleton", out created))
        {
            if (!created)
                return;
            Run();
        }
    }

    static void Run()
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string outFile = Path.Combine(dir, "input.txt");
        string activeFile = Path.Combine(dir, "active.txt");
        AudioTracker audio = new AudioTracker(dir);

        Process game = null;
        bool sawGame = false;
        bool wasForeground = false;
        bool freeCamActive = false;
        int activeCheck = 0;
        POINT lastPos = new POINT();
        long totalDx = 0;
        long totalDy = 0;
        string lastWritten = null;

        while (true)
        {
            if (game != null && game.HasExited)
            {
                audio.Detach();
                if (sawGame)
                    break;
                game = null;
            }

            if (game == null)
            {
                game = FindGame();
                if (game == null)
                {
                    Thread.Sleep(200);
                    continue;
                }
                sawGame = true;
                wasForeground = false;
                audio.Attach(game);
            }

            audio.Update();

            bool foreground = false;
            IntPtr hwnd = GetForegroundWindow();
            uint fgPid;
            GetWindowThreadProcessId(hwnd, out fgPid);
            if (fgPid == (uint)game.Id)
                foreground = true;

            int rx = 0;
            int ry = 0;

            if (foreground)
            {
                if (activeCheck <= 0)
                {
                    activeCheck = 12;
                    try
                    {
                        freeCamActive = File.Exists(activeFile) &&
                            File.ReadAllText(activeFile).Trim() == "1";
                    }
                    catch
                    {
                        freeCamActive = false;
                    }
                }
                activeCheck--;

                POINT p;
                if (GetCursorPos(out p))
                {
                    if (wasForeground)
                    {
                        totalDx += p.X - lastPos.X;
                        totalDy += p.Y - lastPos.Y;
                    }
                    lastPos = p;

                    // 自由视角开启时：光标贴到游戏窗口边缘就往窗口中心拉回，
                    // 避免一直往一侧转视角时光标卡在屏幕边缘再也转不动
                    if (freeCamActive)
                    {
                        RECT wr;
                        if (GetWindowRect(hwnd, out wr))
                        {
                            int w = wr.Right - wr.Left;
                            int h = wr.Bottom - wr.Top;
                            if (w > 0 && h > 0)
                            {
                                int margin = 60;
                                if (p.X <= wr.Left + margin || p.X >= wr.Right - 1 - margin ||
                                    p.Y <= wr.Top + margin || p.Y >= wr.Bottom - 1 - margin)
                                {
                                    int cx = wr.Left + w / 2;
                                    int cy = wr.Top + h / 2;
                                    SetCursorPos(cx, cy);
                                    lastPos.X = cx;
                                    lastPos.Y = cy;
                                }
                            }
                        }
                    }
                }
                wasForeground = true;

                if (xinputOk)
                {
                    try
                    {
                        XINPUT_STATE st;
                        if (XInputGetState(0, out st) == 0)
                        {
                            rx = (int)Math.Round(st.Gamepad.sThumbRX / 32767.0 * 1000.0);
                            ry = (int)Math.Round(st.Gamepad.sThumbRY / 32767.0 * 1000.0);
                        }
                    }
                    catch (DllNotFoundException)
                    {
                        xinputOk = false;
                    }
                    catch (EntryPointNotFoundException)
                    {
                        xinputOk = false;
                    }
                }
            }
            else
            {
                wasForeground = false;
                activeCheck = 0;
            }

            string text = string.Format(CultureInfo.InvariantCulture, "{0} {1} {2} {3}\n", totalDx, totalDy, rx, ry);
            if (text != lastWritten)
            {
                try
                {
                    File.WriteAllText(outFile, text);
                    lastWritten = text;
                }
                catch (IOException)
                {
                }
                catch (UnauthorizedAccessException)
                {
                }
            }

            Thread.Sleep(8);
        }
    }

    static Process FindGame()
    {
        try
        {
            Process[] all = Process.GetProcessesByName("Game");
            if (all.Length == 0)
                return null;
            return all[0];
        }
        catch
        {
            return null;
        }
    }
}
