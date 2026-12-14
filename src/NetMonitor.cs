// ThrottleTray Lite helpers: live per-app network speeds, the speed test, the Processor tab's
// engine (processor use, priority and core rules, auto-balance), and small UI helpers.
// Compiled into ThrottleTrayLite.exe by build.ps1. ThrottleTrayLite.ps1 loads this file with
// Add-Type instead when it runs on its own (C# 5, so it builds with the compiler in Windows).

using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;

namespace ThrottleTray
{
    // Bytes sent and received per process, from the Microsoft-Windows-Kernel-Network event
    // provider: the same source Resource Monitor uses. It only watches; it changes nothing and
    // needs no driver. Starting it needs administrator rights.
    public static class NetMonitor
    {
        public const string SessionName = "ThrottleTrayLite-NetMonitor";
        const int Slots = 64;   // seconds of history kept per process

        sealed class Counter
        {
            public readonly long[] Sent = new long[Slots];
            public readonly long[] Recv = new long[Slots];
            public long Last = -1;
            public long TotalSent;
            public long TotalRecv;
        }

        static readonly Guid Provider = new Guid("7dd42a49-5329-4832-8dfd-43d979153a88");
        static readonly long ProviderLo;
        static readonly long ProviderHi;
        static readonly object Gate = new object();
        static readonly Stopwatch Clock = new Stopwatch();
        static Dictionary<int, Counter> byPid = new Dictionary<int, Counter>();
        static Counter total = new Counter();
        static EventRecordCallback callback;   // must stay referenced while the trace runs
        static ulong traceHandle;
        static long events;

        static NetMonitor()
        {
            byte[] g = Provider.ToByteArray();
            ProviderLo = BitConverter.ToInt64(g, 0);
            ProviderHi = BitConverter.ToInt64(g, 8);
        }

        public static bool Running { get; private set; }
        public static string LastError { get; private set; }
        public static long EventCount { get { return Interlocked.Read(ref events); } }

        public static bool Start()
        {
            if (Running) return true;
            try
            {
                StopSession();   // one left behind if the app was killed
                lock (Gate)
                {
                    byPid = new Dictionary<int, Counter>();
                    total = new Counter();
                    Clock.Restart();
                }

                ulong session;
                IntPtr props = NewProperties();
                try
                {
                    int err = StartTrace(out session, SessionName, props);
                    if (err == 183) { StopSession(); err = StartTrace(out session, SessionName, props); }   // ERROR_ALREADY_EXISTS
                    if (err != 0) throw new Win32Exception(err);
                }
                finally { Marshal.FreeHGlobal(props); }

                Guid provider = Provider;
                int enable = EnableTraceEx2(session, ref provider, 1 /* enable */, 5 /* verbose */, 0x30 /* IPv4 | IPv6 */, 0, 0, IntPtr.Zero);
                if (enable != 0) { StopSession(); throw new Win32Exception(enable); }

                callback = OnEvent;
                EVENT_TRACE_LOGFILE log = new EVENT_TRACE_LOGFILE();
                log.LoggerName = SessionName;
                log.ProcessTraceMode = 0x00000100 | 0x10000000;   // real time | EVENT_RECORD callbacks
                log.EventRecordCallback = Marshal.GetFunctionPointerForDelegate(callback);
                traceHandle = OpenTrace(ref log);
                if (IsInvalid(traceHandle))
                {
                    int e = Marshal.GetLastWin32Error();
                    StopSession();
                    throw new Win32Exception(e);
                }

                ulong handle = traceHandle;
                Thread worker = new Thread(delegate ()
                {
                    ProcessTrace(new ulong[] { handle }, 1, IntPtr.Zero, IntPtr.Zero);
                    Running = false;
                });
                worker.IsBackground = true;
                worker.Name = "ThrottleTray network events";
                Running = true;
                worker.Start();
                LastError = null;
                return true;
            }
            catch (Exception ex)
            {
                LastError = ex.Message;
                Running = false;
                return false;
            }
        }

        public static void Stop()
        {
            try { StopSession(); } catch { }
            if (traceHandle != 0 && !IsInvalid(traceHandle)) { try { CloseTrace(traceHandle); } catch { } }
            traceHandle = 0;
            Running = false;
        }

        // Average bytes per second over the last `seconds` seconds, per process ID: [received, sent].
        public static Dictionary<int, double[]> Rates(int seconds)
        {
            Dictionary<int, double[]> result = new Dictionary<int, double[]>();
            lock (Gate)
            {
                long now = NowSecond();
                List<int> gone = new List<int>();
                foreach (KeyValuePair<int, Counter> kv in byPid)
                {
                    if (kv.Value.Last < now - Slots) { gone.Add(kv.Key); continue; }
                    double[] r = Average(kv.Value, now, seconds);
                    if (r[0] > 0 || r[1] > 0) result[kv.Key] = r;
                }
                foreach (int pid in gone) byPid.Remove(pid);
            }
            return result;
        }

        // Average bytes per second over the last `seconds` seconds, all apps: [received, sent].
        public static double[] TotalRate(int seconds)
        {
            lock (Gate) return Average(total, NowSecond(), seconds);
        }

        // Bytes since monitoring started, all apps: [received, sent].
        public static long[] TotalBytes()
        {
            lock (Gate) return new long[] { total.TotalRecv, total.TotalSent };
        }

        // Bytes since monitoring started, per process ID: [received, sent]. Processes that have
        // been quiet for about a minute are dropped.
        public static Dictionary<int, long[]> BytesByProcess()
        {
            Dictionary<int, long[]> result = new Dictionary<int, long[]>();
            lock (Gate)
            {
                foreach (KeyValuePair<int, Counter> kv in byPid) result[kv.Key] = new long[] { kv.Value.TotalRecv, kv.Value.TotalSent };
            }
            return result;
        }

        static long NowSecond() { return Clock.ElapsedMilliseconds / 1000; }

        // Clears the per-second slots between the counter's last write and `second`.
        static void Advance(Counter c, long second)
        {
            if (second <= c.Last) return;
            if (c.Last < 0 || second - c.Last >= Slots)
            {
                Array.Clear(c.Sent, 0, Slots);
                Array.Clear(c.Recv, 0, Slots);
            }
            else
            {
                for (long t = c.Last + 1; t <= second; t++)
                {
                    int i = (int)(t % Slots);
                    c.Sent[i] = 0;
                    c.Recv[i] = 0;
                }
            }
            c.Last = second;
        }

        static double[] Average(Counter c, long now, int seconds)
        {
            Advance(c, now);
            int span = (int)Math.Min(Math.Max(1, Math.Min(seconds, Slots - 2)), Math.Max(1, now));
            long recv = 0, sent = 0;
            for (long t = now - span; t < now; t++)
            {
                if (t < 0) continue;
                int i = (int)(t % Slots);
                recv += c.Recv[i];
                sent += c.Sent[i];
            }
            return new double[] { recv / (double)span, sent / (double)span };
        }

        static void Add(int pid, long size, bool sent)
        {
            lock (Gate)
            {
                long second = NowSecond();
                Counter c;
                if (!byPid.TryGetValue(pid, out c)) { c = new Counter(); byPid[pid] = c; }
                Bump(c, second, size, sent);
                Bump(total, second, size, sent);
            }
        }

        static void Bump(Counter c, long second, long size, bool sent)
        {
            Advance(c, second);
            int i = (int)(second % Slots);
            if (sent) { c.Sent[i] += size; c.TotalSent += size; }
            else { c.Recv[i] += size; c.TotalRecv += size; }
        }

        // EVENT_RECORD layout: provider GUID at 24, event ID at 40, UserDataLength at 86,
        // ExtendedData pointer at 88, then the UserData pointer.
        static void OnEvent(IntPtr record)
        {
            try
            {
                if (Marshal.ReadInt64(record, 24) != ProviderLo || Marshal.ReadInt64(record, 32) != ProviderHi) return;
                bool sent, v6;
                switch (Marshal.ReadInt16(record, 40) & 0xFFFF)
                {
                    case 10: case 42: sent = true; v6 = false; break;    // TCP/UDP over IPv4, sent
                    case 11: case 43: sent = false; v6 = false; break;   // TCP/UDP over IPv4, received
                    case 26: case 58: sent = true; v6 = true; break;     // TCP/UDP over IPv6, sent
                    case 27: case 59: sent = false; v6 = true; break;    // TCP/UDP over IPv6, received
                    default: return;
                }
                int length = Marshal.ReadInt16(record, 86) & 0xFFFF;
                IntPtr data = Marshal.ReadIntPtr(record, 88 + IntPtr.Size);
                if (data == IntPtr.Zero || length < (v6 ? 40 : 16)) return;

                // Payload: PID, size, destination address, source address, ...
                int pid = Marshal.ReadInt32(data, 0);
                long size = (uint)Marshal.ReadInt32(data, 4);
                bool loopback = v6 ? (IsLoopback6(data, 8) || IsLoopback6(data, 24))
                                   : (Marshal.ReadByte(data, 8) == 127 || Marshal.ReadByte(data, 12) == 127);
                if (loopback) return;   // traffic inside this PC isn't internet traffic
                Interlocked.Increment(ref events);
                Add(pid, size, sent);
            }
            catch { }
        }

        static bool IsLoopback6(IntPtr data, int offset)
        {
            for (int i = 0; i < 10; i++) if (Marshal.ReadByte(data, offset + i) != 0) return false;
            byte b10 = Marshal.ReadByte(data, offset + 10), b11 = Marshal.ReadByte(data, offset + 11);
            if (b10 == 0xFF && b11 == 0xFF) return Marshal.ReadByte(data, offset + 12) == 127;   // ::ffff:127.x.x.x
            if (b10 != 0 || b11 != 0) return false;
            return Marshal.ReadInt32(data, offset + 12) == 0x01000000;   // ::1
        }

        static bool IsInvalid(ulong handle) { return handle == ulong.MaxValue || handle == 0xFFFFFFFFUL; }

        static void StopSession()
        {
            IntPtr props = NewProperties();
            try { ControlTrace(0, SessionName, props, 1 /* stop */); }
            finally { Marshal.FreeHGlobal(props); }
        }

        static IntPtr NewProperties()
        {
            int baseSize = Marshal.SizeOf(typeof(EVENT_TRACE_PROPERTIES));
            int size = baseSize + 2048;   // room for the session name after the struct
            IntPtr p = Marshal.AllocHGlobal(size);
            Marshal.Copy(new byte[size], 0, p, size);
            EVENT_TRACE_PROPERTIES props = new EVENT_TRACE_PROPERTIES();
            props.Wnode.BufferSize = (uint)size;
            props.Wnode.Flags = 0x00020000;     // WNODE_FLAG_TRACED_GUID
            props.Wnode.ClientContext = 1;      // QueryPerformanceCounter timestamps
            props.LogFileMode = 0x00000100;     // EVENT_TRACE_REAL_TIME_MODE
            props.BufferSize = 64;              // KB
            props.MinimumBuffers = 8;
            props.MaximumBuffers = 64;
            props.FlushTimer = 1;               // deliver events at least every second
            props.LoggerNameOffset = (uint)baseSize;
            Marshal.StructureToPtr(props, p, false);
            return p;
        }

        [UnmanagedFunctionPointer(CallingConvention.Winapi)]
        delegate void EventRecordCallback(IntPtr eventRecord);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int StartTrace(out ulong sessionHandle, string sessionName, IntPtr properties);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int ControlTrace(ulong sessionHandle, string sessionName, IntPtr properties, uint controlCode);

        [DllImport("advapi32.dll")]
        static extern int EnableTraceEx2(ulong sessionHandle, ref Guid providerId, uint controlCode, byte level,
            ulong matchAnyKeyword, ulong matchAllKeyword, uint timeout, IntPtr enableParameters);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern ulong OpenTrace(ref EVENT_TRACE_LOGFILE logfile);

        [DllImport("advapi32.dll")]
        static extern int ProcessTrace(ulong[] handles, uint handleCount, IntPtr startTime, IntPtr endTime);

        [DllImport("advapi32.dll")]
        static extern int CloseTrace(ulong traceHandle);

        [StructLayout(LayoutKind.Sequential)]
        struct WNODE_HEADER
        {
            public uint BufferSize;
            public uint ProviderId;
            public ulong HistoricalContext;
            public long TimeStamp;
            public Guid Guid;
            public uint ClientContext;
            public uint Flags;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct EVENT_TRACE_PROPERTIES
        {
            public WNODE_HEADER Wnode;
            public uint BufferSize, MinimumBuffers, MaximumBuffers, MaximumFileSize, LogFileMode, FlushTimer, EnableFlags;
            public int AgeLimit;
            public uint NumberOfBuffers, FreeBuffers, EventsLost, BuffersWritten, LogBuffersLost, RealTimeBuffersLost;
            public IntPtr LoggerThreadId;
            public uint LogFileNameOffset, LoggerNameOffset;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct EVENT_TRACE_HEADER
        {
            public ushort Size, FieldTypeFlags;
            public uint Version, ThreadId, ProcessId;
            public long TimeStamp;
            public Guid Guid;
            public uint KernelTime, UserTime;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct EVENT_TRACE
        {
            public EVENT_TRACE_HEADER Header;
            public uint InstanceId, ParentInstanceId;
            public Guid ParentGuid;
            public IntPtr MofData;
            public uint MofLength, ClientContext;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct SYSTEMTIME
        {
            public ushort Year, Month, DayOfWeek, Day, Hour, Minute, Second, Milliseconds;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct TIME_ZONE_INFORMATION
        {
            public int Bias;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string StandardName;
            public SYSTEMTIME StandardDate;
            public int StandardBias;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DaylightName;
            public SYSTEMTIME DaylightDate;
            public int DaylightBias;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct TRACE_LOGFILE_HEADER
        {
            public uint BufferSize, Version, ProviderVersion, NumberOfProcessors;
            public long EndTime;
            public uint TimerResolution, MaximumFileSize, LogFileMode, BuffersWritten;
            public Guid LogInstanceGuid;
            public IntPtr LoggerName, LogFileName;
            public TIME_ZONE_INFORMATION TimeZone;
            public long BootTime, PerfFreq, StartTime;
            public uint ReservedFlags, BuffersLost;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct EVENT_TRACE_LOGFILE
        {
            public string LogFileName;
            public string LoggerName;
            public long CurrentTime;
            public uint BuffersRead;
            public uint ProcessTraceMode;
            public EVENT_TRACE CurrentEvent;
            public TRACE_LOGFILE_HEADER LogfileHeader;
            public IntPtr BufferCallback;
            public uint BufferSize, Filled, EventsLost;
            public IntPtr EventRecordCallback;
            public uint IsKernelTrace;
            public IntPtr Context;
        }
    }

    // Measures how fast the connection is, using Cloudflare's speed test servers
    // (speed.cloudflare.com): about 10 seconds of downloading, then 10 of uploading.
    public static class SpeedTest
    {
        const string DownUrl = "https://speed.cloudflare.com/__down?bytes=50000000";
        const string UpUrl = "https://speed.cloudflare.com/__up";
        const long UpChunk = 50000000;
        const int Streams = 6;
        const int WarmupMs = 2000;
        const int MeasureMs = 8000;

        sealed class Flag { public volatile bool Stop; }

        static volatile bool running;
        static volatile string status = "";
        static int finished;

        public static bool Running { get { return running; } }
        public static string Status { get { return status; } }
        public static int Finished { get { return Thread.VolatileRead(ref finished); } }   // goes up by one per finished test
        public static double DownloadMbps { get; private set; }
        public static double UploadMbps { get; private set; }
        public static string Error { get; private set; }

        public static void Start()
        {
            if (running) return;
            running = true;
            Error = null;
            status = "Testing download speed...";
            Thread t = new Thread(Run);
            t.IsBackground = true;
            t.Start();
        }

        static void Run()
        {
            try
            {
                ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
                ServicePointManager.Expect100Continue = false;
                if (ServicePointManager.DefaultConnectionLimit < 32) ServicePointManager.DefaultConnectionLimit = 32;
                double down = Measure(true);
                status = "Testing upload speed...";
                double up = Measure(false);
                DownloadMbps = down;
                UploadMbps = up;
            }
            catch (Exception ex)
            {
                Error = ex.Message;
            }
            finally
            {
                status = "";
                Interlocked.Increment(ref finished);
                running = false;
            }
        }

        static double Measure(bool download)
        {
            long bytes = 0;
            Flag flag = new Flag();
            object gate = new object();
            List<HttpWebRequest> requests = new List<HttpWebRequest>();
            Exception firstError = null;
            Thread[] workers = new Thread[Streams];

            for (int s = 0; s < Streams; s++)
            {
                workers[s] = new Thread(delegate ()
                {
                    byte[] buffer = new byte[65536];
                    if (!download) new Random(Guid.NewGuid().GetHashCode()).NextBytes(buffer);
                    while (!flag.Stop)
                    {
                        try
                        {
                            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(download ? DownUrl : UpUrl);
                            req.UserAgent = "ThrottleTrayLite";
                            req.Timeout = 15000;
                            req.ReadWriteTimeout = 15000;
                            if (!download)
                            {
                                req.Method = "POST";
                                req.ContentType = "application/octet-stream";
                                req.ContentLength = UpChunk;
                                req.AllowWriteStreamBuffering = false;
                            }
                            lock (gate) { if (flag.Stop) break; requests.Add(req); }

                            if (download)
                            {
                                using (WebResponse resp = req.GetResponse())
                                using (Stream stream = resp.GetResponseStream())
                                {
                                    int n;
                                    while (!flag.Stop && (n = stream.Read(buffer, 0, buffer.Length)) > 0) Interlocked.Add(ref bytes, n);
                                }
                            }
                            else
                            {
                                using (Stream stream = req.GetRequestStream())
                                {
                                    long left = UpChunk;
                                    while (!flag.Stop && left > 0)
                                    {
                                        int n = (int)Math.Min(buffer.Length, left);
                                        stream.Write(buffer, 0, n);
                                        left -= n;
                                        Interlocked.Add(ref bytes, n);
                                    }
                                }
                                if (!flag.Stop) req.GetResponse().Close();
                            }
                        }
                        catch (Exception ex)
                        {
                            if (flag.Stop) break;
                            if (firstError == null) firstError = ex;
                            Thread.Sleep(300);
                        }
                    }
                });
                workers[s].IsBackground = true;
                workers[s].Start();
            }

            Thread.Sleep(WarmupMs);   // skip the slow start of each connection
            long start = Interlocked.Read(ref bytes);
            Stopwatch sw = Stopwatch.StartNew();
            Thread.Sleep(MeasureMs);
            long end = Interlocked.Read(ref bytes);
            double secs = sw.Elapsed.TotalSeconds;

            flag.Stop = true;
            lock (gate) { foreach (HttpWebRequest r in requests) { try { r.Abort(); } catch { } } }
            foreach (Thread t in workers) t.Join(3000);

            double mbps = (end - start) * 8.0 / secs / 1000000.0;
            if (mbps < 0.01 && firstError != null)
                throw new Exception((download ? "Download" : "Upload") + " test failed: " + firstError.Message);
            return mbps;
        }
    }

    // A Processor tab rule for one app: its priority class (0 = leave it), the CPU cores it may
    // use (0 = leave them), and efficiency mode.
    public sealed class ProcRule
    {
        public string App;
        public int Priority;
        public ulong Cores;
        public bool Efficiency;

        public ProcRule() { }
        public ProcRule(string app, int priority, ulong cores, bool efficiency)
        {
            App = app; Priority = priority; Cores = cores; Efficiency = efficiency;
        }

        internal string Sig { get { return Priority + "/" + Cores + "/" + Efficiency; } }
    }

    // One app in the Processor tab: all of its processes together.
    public sealed class AppUse
    {
        public string Name;
        public double Cpu;          // % of the whole processor
        public long Memory;         // private working set, bytes (Task Manager's Memory column)
        public int Count;           // processes
        public string Priority = "";
        public string Cores = "";
        public bool Efficiency;
        public int Calmed;          // processes auto-balance has lowered right now
        public bool Blocked;        // Windows (or anti-cheat) refused a rule
        public bool Ruled;          // a rule is applied to it right now
        public string RuleApp;      // the rule that matches it (an exe name or a pattern), if any
        public string Path = "";    // its program file, for the icon ("" if Windows won't say)
        public int Kind = Background;   // which group of the list it goes in, as in Task Manager:

        public const int App = 0;           // it has a window open
        public const int Background = 1;    // any other program
        public const int WindowsPart = 2;   // part of Windows: from the Windows folder, or one Windows needs
    }

    // A group of cores that share one L3 cache. On chips like the Ryzen 7950X3D one group has the
    // big "3D V-Cache" (good for games) and the other the higher clock speeds.
    public sealed class CoreGroup
    {
        public ulong Mask;
        public long CacheBytes;
    }

    // A download on a background thread, for the update check, so the window never waits on the
    // network. The app polls Done, then reads Data or Error. file:// works too (the tests use it).
    public sealed class Download
    {
        public volatile bool Done;
        public byte[] Data;
        public string Error = "";

        public static Download Start(string url, string userAgent, string accept, int maxBytes)
        {
            Download d = new Download();
            Thread t = new Thread(() => d.Run(url, userAgent, accept, maxBytes));
            t.IsBackground = true;   // never keeps the app open
            t.Start();
            return d;
        }

        void Run(string url, string userAgent, string accept, int maxBytes)
        {
            try
            {
                ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;   // GitHub needs TLS 1.2
                WebRequest req = WebRequest.Create(url);
                req.Timeout = 30000;
                HttpWebRequest http = req as HttpWebRequest;
                if (http != null)
                {
                    http.UserAgent = userAgent;
                    http.Accept = accept;
                    http.ReadWriteTimeout = 30000;
                }
                using (WebResponse resp = req.GetResponse())
                using (Stream s = resp.GetResponseStream())
                using (MemoryStream ms = new MemoryStream())
                {
                    byte[] buf = new byte[65536];
                    int n;
                    while ((n = s.Read(buf, 0, buf.Length)) > 0)
                    {
                        ms.Write(buf, 0, n);
                        if (ms.Length > maxBytes) throw new IOException("The download was bigger than expected.");
                    }
                    Data = ms.ToArray();
                }
            }
            catch (WebException ex)
            {
                HttpWebResponse r = ex.Response as HttpWebResponse;
                Error = r != null ? "GitHub answered " + (int)r.StatusCode + " (" + r.StatusDescription + ")." : ex.Message;
            }
            catch (Exception ex) { Error = ex.Message; }
            finally { Done = true; }
        }
    }

    // The Processor tab: processor use per app (read the way Task Manager reads it), per-app rules
    // for priority, CPU cores and efficiency mode, and auto-balance, which lowers a busy background
    // app to Below normal while the processor is overloaded and puts it back once things calm
    // down. Changes go through Windows' documented process functions, the ones Task Manager uses.
    // Everything here runs on the window's thread, once a second (Tick).
    public static class Processor
    {
        [DllImport("ntdll.dll")]
        static extern int NtQuerySystemInformation(int infoClass, IntPtr buffer, int length, out int returned);
        [DllImport("kernel32.dll")]
        static extern bool GetSystemTimes(out long idle, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern IntPtr OpenProcess(int access, bool inherit, int pid);
        [DllImport("kernel32.dll")]
        static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetPriorityClass(IntPtr process, int priorityClass);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern int GetPriorityClass(IntPtr process);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetProcessAffinityMask(IntPtr process, out UIntPtr processMask, out UIntPtr systemMask);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetProcessAffinityMask(IntPtr process, UIntPtr mask);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetProcessInformation(IntPtr process, int infoClass, ref PowerThrottling info, int size);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetProcessInformation(IntPtr process, int infoClass, ref PowerThrottling info, int size);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetLogicalProcessorInformationEx(int relationship, IntPtr buffer, ref int length);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool QueryFullProcessImageName(IntPtr process, int flags, StringBuilder name, ref int size);
        [DllImport("kernel32.dll")]
        static extern IntPtr GetCurrentProcess();
        [DllImport("user32.dll")]
        static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")]
        static extern int GetWindowThreadProcessId(IntPtr window, out int pid);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern int QueryDosDevice(string device, StringBuilder target, int max);
        delegate bool WindowCallback(IntPtr window, IntPtr data);
        [DllImport("user32.dll")]
        static extern bool EnumWindows(WindowCallback callback, IntPtr data);
        [DllImport("user32.dll")]
        static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")]
        static extern IntPtr GetWindow(IntPtr window, int command);
        [DllImport("user32.dll")]
        static extern int GetWindowLong(IntPtr window, int index);
        [DllImport("user32.dll")]
        static extern int GetWindowTextLength(IntPtr window);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern int GetClassName(IntPtr window, StringBuilder name, int max);
        [DllImport("dwmapi.dll")]
        static extern int DwmGetWindowAttribute(IntPtr window, int attribute, out int value, int size);

        [StructLayout(LayoutKind.Sequential)]
        struct PowerThrottling { public uint Version, ControlMask, StateMask; }

        // SystemProcessIdInformation: a process's program path, read without opening the process.
        [StructLayout(LayoutKind.Sequential)]
        struct ProcessIdInfo { public IntPtr ProcessId; public ushort Length, MaximumLength; public IntPtr Buffer; }

        const int QueryLimited = 0x1000, SetInformation = 0x0200;
        public const int Idle = 0x40, BelowNormal = 0x4000, Normal = 0x20, AboveNormal = 0x8000, High = 0x80;

        sealed class Proc
        {
            public int Id;
            public long Created;
            public string Name, Key;
            public long Time;           // processor time used so far, 100 ns units
            public bool HasRate;
            public double Now, Avg;     // % of the whole processor: last second, and smoothed
            public long Memory;
            public int Base;            // base priority: 4 low, 6 below normal, 8 normal, 10 above normal, 13 high
            public bool Seen;
            public int Busy;            // seconds in a row it's been busy while the processor was overloaded
            public bool Calmed, NoCalm;
            public DateTime CalmedAt;
            public ProcRule Applied;    // the rule applied to it, if any
            public ProcRule Match;      // the rule that matches it (worked out once per set of rules)
            public int MatchVersion = -1;
            public string Path;         // full path, read only when a rule needs it
            public string Image;        // full path for the list (icon and group), read once without opening it
            public bool Blocked;
            public bool Saved;
            public int OrigClass;
            public ulong OrigMask;
            public DateTime Enforced;
        }

        // Settings, set by the window.
        public static bool Act;                 // allowed to change processes (admin, and not a test)
        public static bool Balance = true;      // auto-balance on
        public static double BusyTotal = 70;    // the processor counts as overloaded at this % ...
        public static double BusyApp = 8;       // ... and an app as busy at this share of it ...
        public static int BusySeconds = 2;      // ... for this many seconds in a row
        public static double QuietApp = 3;      // an app is quiet again below this share
        public static int MinCalmSeconds = 5;   // calmed apps stay calmed at least this long
        public static string Game = "";         // the priority game (lower case): never calmed
        public static Dictionary<string, bool> Only;   // tests: only these apps (lower case) are ever changed

        // Apps rules and auto-balance never touch: Windows needs them.
        public static readonly Dictionary<string, bool> WindowsApps = Set("system", "registry", "secure system",
            "memory compression", "smss.exe", "csrss.exe", "wininit.exe", "winlogon.exe", "services.exe", "lsass.exe",
            "lsaiso.exe", "svchost.exe", "dwm.exe", "fontdrvhost.exe", "msmpeng.exe", "spoolsv.exe", "sihost.exe",
            "ctfmon.exe", "audiodg.exe");
        // ... and ones auto-balance leaves alone, because slowing them makes the PC feel slow.
        public static readonly Dictionary<string, bool> NoBalance = Set("explorer.exe", "searchhost.exe",
            "startmenuexperiencehost.exe", "shellexperiencehost.exe", "textinputhost.exe", "taskmgr.exe",
            "applicationframehost.exe", "runtimebroker.exe");

        public static double Total;             // processor use over the last second, %
        public static int CalmedCount;          // times auto-balance has calmed an app
        public static readonly List<string> Log = new List<string>();   // recent changes, newest last

        static readonly Dictionary<int, Proc> procs = new Dictionary<int, Proc>();
        static Dictionary<string, ProcRule> rules = new Dictionary<string, ProcRule>(StringComparer.OrdinalIgnoreCase);
        static List<KeyValuePair<Regex, ProcRule>> patterns = new List<KeyValuePair<Regex, ProcRule>>();
        static int rulesVersion;
        static IntPtr buf = IntPtr.Zero;
        static int bufLen = 1 << 20;
        static DateTime last = DateTime.MinValue;
        static long lastIdle, lastBusy;
        static readonly int selfId = Process.GetCurrentProcess().Id;
        static ulong systemMask;

        static Dictionary<string, bool> Set(params string[] names)
        {
            Dictionary<string, bool> d = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            foreach (string n in names) d[n] = true;
            return d;
        }

        // The cores Windows lets processes use: all of them, up to 64.
        public static ulong AllCores
        {
            get
            {
                if (systemMask == 0)
                {
                    UIntPtr p, s;
                    systemMask = GetProcessAffinityMask(GetCurrentProcess(), out p, out s) ? (ulong)s : 0;
                }
                return systemMask;
            }
        }

        public static void Tick()
        {
            DateTime now = DateTime.UtcNow;
            Sample(now);
            string fg = ForegroundApp();
            ApplyRules(now);
            if (Balance && Act) BalanceApps(now, fg); else RestoreCalmed();
        }

        // Re-reads the process list without acting on it (after End task, say).
        public static void Refresh() { Sample(DateTime.UtcNow); }

        static void Sample(DateTime now)
        {
            int returned;
            while (true)
            {
                if (buf == IntPtr.Zero) buf = Marshal.AllocHGlobal(bufLen);
                int status = NtQuerySystemInformation(5 /* SystemProcessInformation */, buf, bufLen, out returned);
                if (status == unchecked((int)0xC0000004) /* buffer too small */)
                {
                    Marshal.FreeHGlobal(buf); buf = IntPtr.Zero;
                    bufLen = Math.Max(bufLen * 2, returned + 65536);
                    continue;
                }
                if (status != 0) throw new Win32Exception("Couldn't read the process list (0x" + status.ToString("X8") + ").");
                break;
            }

            bool x64 = IntPtr.Size == 8;
            int offNameBuf = x64 ? 64 : 60, offBase = x64 ? 72 : 64, offPid = x64 ? 80 : 68;
            double secs = last == DateTime.MinValue ? 0 : (now - last).TotalSeconds;
            last = now;
            int cpus = Environment.ProcessorCount;
            foreach (Proc p in procs.Values) p.Seen = false;

            long offset = 0;
            while (true)
            {
                IntPtr e = new IntPtr(buf.ToInt64() + offset);
                int next = Marshal.ReadInt32(e, 0);
                int pid = (int)Marshal.ReadIntPtr(e, offPid).ToInt64();
                if (pid != 0)   // 0 is the Idle "process"
                {
                    long created = Marshal.ReadInt64(e, 32);
                    long time = Marshal.ReadInt64(e, 40) + Marshal.ReadInt64(e, 48);
                    Proc p;
                    if (!procs.TryGetValue(pid, out p) || p.Created != created)
                    {
                        int nameLen = (ushort)Marshal.ReadInt16(e, 56);
                        IntPtr namePtr = Marshal.ReadIntPtr(e, offNameBuf);
                        string name = namePtr == IntPtr.Zero ? "" : Marshal.PtrToStringUni(namePtr, nameLen / 2);
                        p = new Proc { Id = pid, Created = created, Name = name, Key = name.ToLowerInvariant(), Time = time };
                        procs[pid] = p;   // replaces an older process that had the same ID
                    }
                    else if (secs > 0)
                    {
                        p.Now = Math.Max(0, (time - p.Time) / 1e7 / secs / cpus * 100);
                        p.Avg = p.HasRate ? (p.Avg + p.Now) / 2 : p.Now;
                        p.HasRate = true;
                        p.Time = time;
                    }
                    p.Memory = Marshal.ReadInt64(e, 8);
                    p.Base = Marshal.ReadInt32(e, offBase);
                    p.Seen = true;
                }
                if (next == 0) break;
                offset += next;
            }
            List<int> gone = new List<int>();
            foreach (Proc p in procs.Values) if (!p.Seen) gone.Add(p.Id);
            foreach (int id in gone) procs.Remove(id);

            long idle, kernel, user;
            if (GetSystemTimes(out idle, out kernel, out user))
            {
                long busy = kernel + user;   // kernel time includes idle time
                long dBusy = busy - lastBusy, dIdle = idle - lastIdle;
                if (lastBusy != 0 && dBusy > 0) Total = Math.Max(0, Math.Min(100, (dBusy - dIdle) * 100.0 / dBusy));
                lastBusy = busy; lastIdle = idle;
            }
        }

        static string ForegroundApp()
        {
            int pid;
            GetWindowThreadProcessId(GetForegroundWindow(), out pid);
            Proc p;
            return procs.TryGetValue(pid, out p) ? p.Key : "";
        }

        static bool MayChange(Proc p)
        {
            return Act && p.Id != selfId && p.Id > 4 && !WindowsApps.ContainsKey(p.Key) && (Only == null || Only.ContainsKey(p.Key));
        }

        // ---- rules

        // The rules that apply right now (the window leaves out "only while gaming" rules while the
        // game isn't running). Processes whose rule went away or changed get their old settings back.
        // A rule's App is an exe name ("chrome.exe"), a name pattern ("*chrome*"), or a pattern for
        // the full path when it has a backslash ("*\steamapps\common\*": every Steam game).
        public static void SetRules(ProcRule[] list)
        {
            Dictionary<string, ProcRule> next = new Dictionary<string, ProcRule>(StringComparer.OrdinalIgnoreCase);
            List<KeyValuePair<Regex, ProcRule>> pats = new List<KeyValuePair<Regex, ProcRule>>();
            if (list != null)
            {
                foreach (ProcRule r in list)
                {
                    if (r == null || string.IsNullOrEmpty(r.App)) continue;
                    if (r.App.IndexOfAny(new char[] { '*', '?', '\\' }) < 0) { next[r.App] = r; continue; }
                    string rx = "^" + Regex.Escape(r.App).Replace("\\*", ".*").Replace("\\?", ".") + "$";
                    pats.Add(new KeyValuePair<Regex, ProcRule>(new Regex(rx, RegexOptions.IgnoreCase | RegexOptions.CultureInvariant), r));
                }
            }
            rules = next;
            patterns = pats;
            rulesVersion++;
            foreach (Proc p in procs.Values)
            {
                if (p.Applied == null) continue;
                ProcRule r = RuleFor(p);
                if (r != null && r.App == p.Applied.App && r.Sig == p.Applied.Sig) continue;
                if (!p.Blocked) Undo(p);
                p.Applied = null; p.Blocked = false;
            }
            ApplyRules(DateTime.UtcNow);
        }

        // The rule for a process: by its exe name first, then the first pattern that matches.
        static ProcRule RuleFor(Proc p)
        {
            if (p.MatchVersion == rulesVersion) return p.Match;
            ProcRule r;
            if (!rules.TryGetValue(p.Key, out r))
            {
                r = null;
                foreach (KeyValuePair<Regex, ProcRule> kv in patterns)
                {
                    string target = kv.Value.App.IndexOf('\\') >= 0 ? PathOf(p) : p.Name;
                    if (target != null && kv.Key.IsMatch(target)) { r = kv.Value; break; }
                }
            }
            p.Match = r;
            p.MatchVersion = rulesVersion;
            return r;
        }

        static string PathOf(Proc p)
        {
            if (p.Path == null)
            {
                p.Path = "";
                IntPtr h = OpenProcess(QueryLimited, false, p.Id);
                if (h != IntPtr.Zero)
                {
                    try
                    {
                        StringBuilder sb = new StringBuilder(1024);
                        int n = sb.Capacity;
                        if (QueryFullProcessImageName(h, 0, sb, ref n)) p.Path = sb.ToString();
                    }
                    finally { CloseHandle(h); }
                }
            }
            return p.Path.Length > 0 ? p.Path : null;
        }

        // The program path for the list, read once per process. Windows gives it without opening
        // the process, so this never touches the game (anti-cheat) or needs admin rights.
        static string ImageOf(Proc p)
        {
            if (p.Image != null) return p.Image.Length > 0 ? p.Image : null;
            p.Image = "";
            const int max = 4096;   // bytes
            int size = Marshal.SizeOf(typeof(ProcessIdInfo));
            IntPtr buffer = Marshal.AllocHGlobal(max), info = Marshal.AllocHGlobal(size);
            try
            {
                ProcessIdInfo i = new ProcessIdInfo { ProcessId = new IntPtr(p.Id), MaximumLength = max, Buffer = buffer };
                Marshal.StructureToPtr(i, info, false);
                int returned;
                if (NtQuerySystemInformation(88 /* SystemProcessIdInformation */, info, size, out returned) == 0)
                {
                    i = (ProcessIdInfo)Marshal.PtrToStructure(info, typeof(ProcessIdInfo));
                    if (i.Length > 0) p.Image = DosPath(Marshal.PtrToStringUni(buffer, i.Length / 2)) ?? "";
                }
            }
            finally { Marshal.FreeHGlobal(info); Marshal.FreeHGlobal(buffer); }
            return p.Image.Length > 0 ? p.Image : null;
        }

        // "\Device\HarddiskVolume3\Windows\..." -> "C:\Windows\...". Drive letters are looked up
        // again (at most every 30 seconds) when a path is on a drive not seen before.
        static Dictionary<string, string> drives;
        static DateTime drivesAt;
        static string DosPath(string nt)
        {
            if (nt.StartsWith(@"\??\")) return nt.Substring(4);
            for (int pass = 0; pass < 2; pass++)
            {
                if (drives == null || (pass == 1 && (DateTime.UtcNow - drivesAt).TotalSeconds >= 30))
                {
                    drives = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                    drivesAt = DateTime.UtcNow;
                    StringBuilder target = new StringBuilder(1024);
                    for (char c = 'A'; c <= 'Z'; c++)
                    {
                        string letter = c + ":";
                        if (QueryDosDevice(letter, target, target.Capacity) > 0) drives[target.ToString()] = letter;
                    }
                }
                else if (pass == 1) break;
                foreach (KeyValuePair<string, string> d in drives)
                {
                    if (nt.Length > d.Key.Length && nt[d.Key.Length] == '\\' && nt.StartsWith(d.Key, StringComparison.OrdinalIgnoreCase))
                        return d.Value + nt.Substring(d.Key.Length);
                }
            }
            return null;
        }

        static readonly string WindowsFolder = Environment.GetFolderPath(Environment.SpecialFolder.Windows).TrimEnd('\\') + "\\";
        static readonly Dictionary<string, bool> fromMicrosoft = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);

        // Part of Windows, for the list's groups: a Microsoft program in the Windows folder (drivers
        // install their own services there too), Microsoft Defender, or one Windows needs.
        static bool IsPartOfWindows(string key, string image)
        {
            if (image == null || WindowsApps.ContainsKey(key)) return true;
            if (image.StartsWith(DefenderFolder, StringComparison.OrdinalIgnoreCase)) return true;
            if (!image.StartsWith(WindowsFolder, StringComparison.OrdinalIgnoreCase)) return false;
            bool ms;
            if (!fromMicrosoft.TryGetValue(image, out ms))
            {
                try { ms = (FileVersionInfo.GetVersionInfo(image).CompanyName ?? "").StartsWith("Microsoft", StringComparison.OrdinalIgnoreCase); }
                catch { ms = true; }   // can't read it: leave it with Windows
                fromMicrosoft[image] = ms;
            }
            return ms;
        }
        static readonly string DefenderFolder = System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), @"Microsoft\Windows Defender\");

        // The program path of a running app, by name ("Discord.exe"), for the Network tab's icons.
        // Null if it isn't running (as of the last Tick) or Windows won't say.
        public static string PathOfApp(string name)
        {
            if (string.IsNullOrEmpty(name)) return null;
            string key = name.ToLowerInvariant();
            foreach (Proc p in procs.Values)
            {
                if (p.Key != key || p.Id <= 0) continue;
                string image = ImageOf(p);
                if (image != null) return image;
            }
            return null;
        }

        // Processes with a window open on the desktop, the way Task Manager's "Apps" counts them:
        // visible, top-level, with a title, and not hidden by Windows (cloaked) or the desktop itself.
        public static Dictionary<int, bool> WindowedProcesses()
        {
            Dictionary<int, bool> pids = new Dictionary<int, bool>();
            StringBuilder cls = new StringBuilder(64);
            EnumWindows(delegate (IntPtr w, IntPtr data)
            {
                if (!IsWindowVisible(w) || GetWindow(w, 4 /* GW_OWNER */) != IntPtr.Zero) return true;
                if ((GetWindowLong(w, -20 /* GWL_EXSTYLE */) & 0x80 /* WS_EX_TOOLWINDOW */) != 0) return true;
                if (GetWindowTextLength(w) == 0) return true;
                int cloaked;
                if (DwmGetWindowAttribute(w, 14 /* DWMWA_CLOAKED */, out cloaked, 4) == 0 && cloaked != 0) return true;
                cls.Length = 0;
                GetClassName(w, cls, cls.Capacity);
                string c = cls.ToString();
                if (c == "Progman" || c == "WorkerW") return true;   // the desktop
                int pid;
                GetWindowThreadProcessId(w, out pid);
                if (pid > 0) pids[pid] = true;
                return true;
            }, IntPtr.Zero);
            return pids;
        }

        static void ApplyRules(DateTime now)
        {
            foreach (Proc p in procs.Values)
            {
                ProcRule r = RuleFor(p);
                if (r == null || !MayChange(p)) continue;
                if (p.Applied == null)
                {
                    p.Calmed = false;
                    p.Blocked = !Apply(p, r);
                    p.Applied = r;
                    if (!p.Blocked && r.Priority != 0) p.Base = BaseOf(r.Priority);   // the list shows it at once
                    p.Enforced = now;
                    if (p.Blocked) Note("Couldn't apply the rule to " + p.Name + ": Windows refused (an anti-cheat can do this)");
                }
                else if (!p.Blocked && r.Priority != 0 && ClassOf(p.Base) != r.Priority && (now - p.Enforced).TotalSeconds >= 5)
                {
                    // The app changed its own priority back: set it again (at most every 5 seconds).
                    p.Enforced = now;
                    if (Change(p.Id, r.Priority)) p.Base = BaseOf(r.Priority);
                }
            }
        }

        static bool Apply(Proc p, ProcRule r)
        {
            IntPtr h = OpenProcess(SetInformation | QueryLimited, false, p.Id);
            if (h == IntPtr.Zero) return false;
            try
            {
                if (!p.Saved)
                {
                    p.OrigClass = GetPriorityClass(h);
                    UIntPtr pm, sm;
                    p.OrigMask = GetProcessAffinityMask(h, out pm, out sm) ? (ulong)pm : 0;
                    p.Saved = true;
                }
                bool ok = true;
                if (r.Priority != 0) ok &= SetPriorityClass(h, r.Priority);
                ulong mask = r.Cores & AllCores;
                if (mask != 0) ok &= SetProcessAffinityMask(h, new UIntPtr(mask));
                if (r.Efficiency) ok &= SetEfficiency(h, true);
                return ok;
            }
            finally { CloseHandle(h); }
        }

        static void Undo(Proc p)
        {
            ProcRule r = p.Applied;
            if (r == null || !Act) return;
            IntPtr h = OpenProcess(SetInformation | QueryLimited, false, p.Id);
            if (h == IntPtr.Zero) return;
            try
            {
                int back = p.OrigClass != 0 ? p.OrigClass : Normal;
                if (r.Priority != 0 && SetPriorityClass(h, back)) p.Base = BaseOf(back);
                if ((r.Cores & AllCores) != 0) SetProcessAffinityMask(h, new UIntPtr(p.OrigMask != 0 ? p.OrigMask : AllCores));
                if (r.Efficiency) SetEfficiency(h, false);
            }
            finally { CloseHandle(h); }
        }

        // Efficiency mode, as in Task Manager: Windows runs the app slowly and power-efficiently.
        // Off hands the choice back to Windows.
        static bool SetEfficiency(IntPtr h, bool on)
        {
            PowerThrottling s = new PowerThrottling { Version = 1, ControlMask = on ? 1u : 0u, StateMask = on ? 1u : 0u };
            return SetProcessInformation(h, 4 /* ProcessPowerThrottling */, ref s, Marshal.SizeOf(s));
        }

        static bool Change(int pid, int priorityClass)
        {
            IntPtr h = OpenProcess(SetInformation | QueryLimited, false, pid);
            if (h == IntPtr.Zero) return false;
            try { return SetPriorityClass(h, priorityClass); } finally { CloseHandle(h); }
        }

        public static int BaseOf(int priorityClass)
        {
            switch (priorityClass)
            {
                case Idle: return 4;
                case BelowNormal: return 6;
                case AboveNormal: return 10;
                case High: return 13;
                case 0x100: return 24;
                default: return 8;
            }
        }

        // The priority class a base priority belongs to. Windows can nudge a process's base a step
        // (a service at 9 is still Normal), so this goes by range, the way Task Manager shows it.
        public static int ClassOf(int basePriority)
        {
            if (basePriority <= 4) return Idle;
            if (basePriority <= 6) return BelowNormal;
            if (basePriority <= 9) return Normal;
            if (basePriority <= 12) return AboveNormal;
            if (basePriority <= 15) return High;
            return 0x100;
        }

        public static string PriorityName(int basePriority)
        {
            switch (ClassOf(basePriority))
            {
                case Idle: return "Low";
                case BelowNormal: return "Below normal";
                case Normal: return "Normal";
                case AboveNormal: return "Above normal";
                case High: return "High";
                default: return "Realtime";
            }
        }

        // ---- auto-balance

        static void BalanceApps(DateTime now, string fg)
        {
            foreach (Proc p in procs.Values)
            {
                if (p.Calmed)
                {
                    if (ClassOf(p.Base) != BelowNormal) { p.Calmed = false; continue; }   // something else changed it since: leave it be
                    bool quiet = p.Now < QuietApp || Total < BusyTotal - 20 || p.Key == fg || p.Key == Game || RuleFor(p) != null;
                    if (quiet && (now - p.CalmedAt).TotalSeconds >= MinCalmSeconds)
                    {
                        if (Change(p.Id, Normal)) p.Base = 8;
                        p.Calmed = false;
                        Note("Put " + p.Name + " back to Normal");
                    }
                    continue;
                }
                bool candidate = ClassOf(p.Base) == Normal && !p.NoCalm && p.Key != fg && p.Key != Game && RuleFor(p) == null
                                 && !NoBalance.ContainsKey(p.Key) && MayChange(p);
                p.Busy = candidate && Total >= BusyTotal && p.Now >= BusyApp ? p.Busy + 1 : 0;
                if (p.Busy < BusySeconds) continue;
                p.Busy = 0;
                if (Change(p.Id, BelowNormal))
                {
                    p.Calmed = true; p.CalmedAt = now; CalmedCount++; p.Base = 6;
                    Note(string.Format("Calmed {0} to Below normal: it used {1:0}% of the processor while it was {2:0}% busy", p.Name, p.Now, Total));
                }
                else p.NoCalm = true;   // Windows won't let us: don't keep trying
            }
        }

        // Puts every app auto-balance calmed back to Normal.
        public static void RestoreCalmed()
        {
            foreach (Proc p in procs.Values)
            {
                if (!p.Calmed) continue;
                if (ClassOf(p.Base) == BelowNormal && Act && Change(p.Id, Normal)) p.Base = 8;
                p.Calmed = false;
            }
        }

        static void Note(string text)
        {
            Log.Add(DateTime.Now.ToString("T") + "  " + text);
            if (Log.Count > 200) Log.RemoveAt(0);
        }

        // ---- for the list

        // Every app, with its processes added up. With details, the CPU cores and efficiency mode
        // are read too (the priority game only when it has a rule: no need to open it otherwise).
        public static List<AppUse> Apps(bool details)
        {
            Dictionary<string, AppUse> apps = new Dictionary<string, AppUse>(StringComparer.OrdinalIgnoreCase);
            Dictionary<string, ulong> masks = new Dictionary<string, ulong>(StringComparer.OrdinalIgnoreCase);
            Dictionary<string, bool> windowed = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            Dictionary<string, bool> notWindows = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            Dictionary<int, bool> withWindow = WindowedProcesses();
            foreach (Proc p in procs.Values)
            {
                if (p.Id <= 0 || p.Name.Length == 0) continue;
                AppUse a;
                if (!apps.TryGetValue(p.Key, out a))
                {
                    a = new AppUse { Name = p.Name, Priority = PriorityName(p.Base) };
                    apps[p.Key] = a;
                }
                string image = ImageOf(p);
                if (image != null && a.Path.Length == 0) a.Path = image;
                if (withWindow.ContainsKey(p.Id)) windowed[p.Key] = true;
                if (!IsPartOfWindows(p.Key, image)) notWindows[p.Key] = true;
                a.Cpu += p.Avg;
                a.Memory += p.Memory;
                a.Count++;
                if (a.Priority != PriorityName(p.Base)) a.Priority = "Mixed";
                if (p.Calmed) a.Calmed++;
                if (p.Applied != null) { a.Ruled = true; if (p.Blocked) a.Blocked = true; }
                ProcRule match = RuleFor(p);
                if (match != null) a.RuleApp = match.App;

                if (!details || (p.Key == Game && p.Applied == null)) continue;
                IntPtr h = OpenProcess(QueryLimited, false, p.Id);
                if (h == IntPtr.Zero) continue;
                try
                {
                    UIntPtr pm, sm;
                    if (GetProcessAffinityMask(h, out pm, out sm))
                    {
                        ulong m = (ulong)pm, seen;
                        if (!masks.TryGetValue(p.Key, out seen)) masks[p.Key] = m;
                        else if (seen != m) masks[p.Key] = ulong.MaxValue;   // mixed
                    }
                    PowerThrottling s = new PowerThrottling { Version = 1 };
                    if (GetProcessInformation(h, 4, ref s, Marshal.SizeOf(s)) && (s.ControlMask & 1) != 0 && (s.StateMask & 1) != 0) a.Efficiency = true;
                }
                finally { CloseHandle(h); }
            }
            foreach (KeyValuePair<string, ulong> kv in masks)
            {
                apps[kv.Key].Cores = kv.Value == ulong.MaxValue ? "Mixed" : (kv.Value & AllCores) == AllCores ? "All" : FormatCores(kv.Value);
            }
            foreach (KeyValuePair<string, AppUse> kv in apps)
            {
                kv.Value.Kind = windowed.ContainsKey(kv.Key) ? AppUse.App : notWindows.ContainsKey(kv.Key) ? AppUse.Background : AppUse.WindowsPart;
            }
            return new List<AppUse>(apps.Values);
        }

        // ---- cores

        // "0-15, 20" -> a mask with those cores. 0 if the text has no valid cores.
        public static ulong ParseCores(string text)
        {
            ulong mask = 0;
            if (string.IsNullOrEmpty(text)) return 0;
            foreach (string part in text.Split(','))
            {
                string t = part.Trim();
                if (t.Length == 0) continue;
                string[] ends = t.Split('-');
                int a, b;
                if (!int.TryParse(ends[0].Trim(), out a)) return 0;
                b = a;
                if (ends.Length == 2 && !int.TryParse(ends[1].Trim(), out b)) return 0;
                if (ends.Length > 2 || a < 0 || b > 63 || b < a) return 0;
                for (int i = a; i <= b; i++) mask |= 1UL << i;
            }
            return mask;
        }

        public static string FormatCores(ulong mask)
        {
            List<string> parts = new List<string>();
            int i = 0;
            while (i < 64)
            {
                if ((mask & (1UL << i)) == 0) { i++; continue; }
                int start = i;
                while (i < 64 && (mask & (1UL << i)) != 0) i++;
                parts.Add(i - 1 == start ? start.ToString() : start + "-" + (i - 1));
            }
            return string.Join(", ", parts.ToArray());
        }

        // Groups of cores that share an L3 cache (Windows numbers them the way Task Manager does).
        public static List<CoreGroup> CacheGroups()
        {
            List<CoreGroup> groups = new List<CoreGroup>();
            int len = 0;
            GetLogicalProcessorInformationEx(2 /* RelationCache */, IntPtr.Zero, ref len);
            if (len <= 0) return groups;
            IntPtr mem = Marshal.AllocHGlobal(len);
            try
            {
                if (!GetLogicalProcessorInformationEx(2, mem, ref len)) return groups;
                int offset = 0;
                while (offset < len)
                {
                    IntPtr e = new IntPtr(mem.ToInt64() + offset);
                    int size = Marshal.ReadInt32(e, 4);
                    byte level = Marshal.ReadByte(e, 8);
                    long cache = (uint)Marshal.ReadInt32(e, 12);
                    ulong mask = (ulong)Marshal.ReadIntPtr(e, 40).ToInt64();
                    short group = Marshal.ReadInt16(e, 40 + IntPtr.Size);
                    if (level == 3 && group == 0 && mask != 0) groups.Add(new CoreGroup { Mask = mask, CacheBytes = cache });
                    if (size <= 0) break;
                    offset += size;
                }
            }
            finally { Marshal.FreeHGlobal(mem); }
            return groups;
        }
    }

    public static class Ui
    {
        [DllImport("user32.dll")]
        static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);

        // Progress bar colour: 1 green, 2 red, 3 yellow.
        public static void SetBarState(ProgressBar bar, int state)
        {
            SendMessage(bar.Handle, 0x410 /* PBM_SETSTATE */, (IntPtr)state, IntPtr.Zero);
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, string lParam);

        // Grey hint text in an empty text box, kept while it has focus (EM_SETCUEBANNER).
        public static void SetCue(TextBox box, string text)
        {
            if (box.IsHandleCreated) SendMessage(box.Handle, 0x1501, (IntPtr)1, text);
            box.HandleCreated += delegate { SendMessage(box.Handle, 0x1501, (IntPtr)1, text); };
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        static extern IntPtr SHGetFileInfo(string path, uint attributes, ref FileInfo info, int size, uint flags);
        [DllImport("user32.dll")]
        static extern bool DestroyIcon(IntPtr icon);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct FileInfo
        {
            public IntPtr Icon;
            public int IconIndex;
            public uint Attributes;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string DisplayName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 80)] public string TypeName;
        }

        // A program's small icon, as File Explorer shows it. With no path: Windows' plain program
        // icon. Null if Windows has none.
        public static System.Drawing.Bitmap SmallIcon(string path)
        {
            FileInfo info = new FileInfo();
            uint flags = 0x100 /* SHGFI_ICON */ | 0x1 /* SHGFI_SMALLICON */, attributes = 0;
            if (string.IsNullOrEmpty(path)) { path = ".exe"; flags |= 0x10 /* SHGFI_USEFILEATTRIBUTES */; attributes = 0x80 /* normal file */; }
            if (SHGetFileInfo(path, attributes, ref info, Marshal.SizeOf(info), flags) == IntPtr.Zero || info.Icon == IntPtr.Zero) return null;
            try
            {
                using (System.Drawing.Icon icon = System.Drawing.Icon.FromHandle(info.Icon)) return icon.ToBitmap();
            }
            finally { DestroyIcon(info.Icon); }
        }

        [StructLayout(LayoutKind.Sequential)]
        struct ListGroup
        {
            public int Size, Mask;
            public IntPtr Header; public int HeaderLength;
            public IntPtr Footer; public int FooterLength;
            public int GroupId, StateMask, State, Align;
            public IntPtr Subtitle; public uint SubtitleLength;
            public IntPtr Task; public uint TaskLength;
            public IntPtr DescriptionTop; public uint DescriptionTopLength;
            public IntPtr DescriptionBottom; public uint DescriptionBottomLength;
            public int TitleImage, ExtendedImage, FirstItem;
            public uint Items;
            public IntPtr SubsetTitle; public uint SubsetTitleLength;
        }

        [DllImport("user32.dll")]
        static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, ref ListGroup group);

        static int GroupId(ListViewGroup group)
        {
            return (int)typeof(ListViewGroup).GetProperty("ID", BindingFlags.Instance | BindingFlags.NonPublic).GetValue(group, null);
        }

        // Sets a list group's header and makes it collapsible (click its header to fold it away),
        // collapsed or not. Done directly, because changing ListViewGroup.Header unfolds it again.
        public static void SetGroup(ListView list, ListViewGroup group, string header, bool collapsed)
        {
            if (!list.IsHandleCreated) return;
            ListGroup g = new ListGroup();
            g.Size = Marshal.SizeOf(g);
            g.Mask = 0x1 /* LVGF_HEADER */ | 0x4 /* LVGF_STATE */;
            g.Header = Marshal.StringToHGlobalUni(header);
            g.HeaderLength = header.Length;
            g.StateMask = 0x1 /* LVGS_COLLAPSED */ | 0x8 /* LVGS_COLLAPSIBLE */;
            g.State = 0x8 | (collapsed ? 0x1 : 0);
            try { SendMessage(list.Handle, 0x1093 /* LVM_SETGROUPINFO */, (IntPtr)GroupId(group), ref g); }
            finally { Marshal.FreeHGlobal(g.Header); }
        }

        public static bool IsGroupCollapsed(ListView list, ListViewGroup group)
        {
            if (!list.IsHandleCreated) return false;
            return ((long)SendMessage(list.Handle, 0x105C /* LVM_GETGROUPSTATE */, (IntPtr)GroupId(group), (IntPtr)0x1) & 0x1) != 0;
        }

        // Stops a list from flickering when its numbers update.
        public static void DoubleBuffer(Control control)
        {
            PropertyInfo p = typeof(Control).GetProperty("DoubleBuffered", BindingFlags.Instance | BindingFlags.NonPublic);
            p.SetValue(control, true, null);
        }

        [DllImport("user32.dll")]
        static extern bool ShowWindow(IntPtr hWnd, int cmd);

        [DllImport("user32.dll")]
        static extern bool PrintWindow(IntPtr hWnd, IntPtr hdc, uint flags);

        // Test aid: a picture of the window as Windows really draws it (progress bar fills
        // included), taken off-screen without taking focus or showing on the taskbar.
        public static System.Drawing.Bitmap Capture(Form form)
        {
            form.ShowInTaskbar = false;
            form.StartPosition = FormStartPosition.Manual;
            form.Location = new System.Drawing.Point(-20000, -20000);
            ShowWindow(form.Handle, 4 /* SW_SHOWNOACTIVATE */);
            for (int i = 0; i < 15; i++) { Application.DoEvents(); Thread.Sleep(100); }
            form.Refresh();   // repaint everything now, children included
            Application.DoEvents();
            System.Drawing.Bitmap bmp = new System.Drawing.Bitmap(form.Width, form.Height);
            using (System.Drawing.Graphics g = System.Drawing.Graphics.FromImage(bmp))
            {
                IntPtr hdc = g.GetHdc();
                PrintWindow(form.Handle, hdc, 2 /* PW_RENDERFULLCONTENT */);
                g.ReleaseHdc(hdc);
            }
            ShowWindow(form.Handle, 0 /* SW_HIDE */);
            return bmp;
        }
    }

    // Sorts the app list by a column: numbers (kept in each cell's Tag) by value, text by name.
    public sealed class ListSorter : IComparer
    {
        public int Column;
        public bool Descending;

        public int Compare(object x, object y)
        {
            ListViewItem a = (ListViewItem)x, b = (ListViewItem)y;
            int r = 0;
            if (Column > 0)
            {
                object ta = Column < a.SubItems.Count ? a.SubItems[Column].Tag : null;
                object tb = Column < b.SubItems.Count ? b.SubItems[Column].Tag : null;
                bool na = ta is double, nb = tb is double;
                if (na && nb) r = ((double)ta).CompareTo((double)tb);
                else if (na != nb) r = na ? 1 : -1;
                else r = string.Compare(Cell(a), Cell(b), StringComparison.CurrentCultureIgnoreCase);
                if (Descending) r = -r;
                if (r == 0) r = string.Compare(a.Text, b.Text, StringComparison.CurrentCultureIgnoreCase);
            }
            else
            {
                r = string.Compare(a.Text, b.Text, StringComparison.CurrentCultureIgnoreCase);
                if (Descending) r = -r;
            }
            return r;
        }

        string Cell(ListViewItem item) { return Column < item.SubItems.Count ? item.SubItems[Column].Text : ""; }
    }
}
