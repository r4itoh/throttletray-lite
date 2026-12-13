// ThrottleTray Lite helpers: live per-app network speeds, the speed test, and small UI helpers.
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
