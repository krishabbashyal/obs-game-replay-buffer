// Overlay toast + sound helper for game_replay_buffer.lua.
//
// The OBS script starts one copy in server mode when OBS starts. It stays running (tiny, idle)
// and shows toasts instantly when the script sends a message over a named pipe. It exits
// together with OBS.
//
//   ClipToast.exe --server <obs pid>
//   ClipToast.exe --send <kind> "<title>" "<subtitle>" <sound 1|0> <show 1|0>   (for testing)
//   ClipToast.exe --render <out.png> <kind> "<title>" "<subtitle>" [scale]       (README images)
//   ClipToast.exe --wav <folder>                                                 (export the sounds)
//
// kinds: start | stop | saving | saved | warn
// The toast never takes focus and clicks pass through it, so it is safe over a game.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.IO;
using System.IO.Pipes;
using System.Media;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

class ClipToast : Form
{
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);

    const string PipeName = "OBSClipToast";
    static readonly Color Bg = Color.FromArgb(22, 22, 26);
    const int BaseW = 330, BaseH = 64, BaseRadius = 12, EdgeMargin = 24;
    const int FadeIn = 120, FadeOut = 300;

    string kind = "saved", title = "", sub = "";
    readonly float s;
    readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
    readonly Stopwatch clock = new Stopwatch();
    bool visible, skipFadeIn;
    int holdMs;

    // ------------------------------------------------------------------ sounds
    static readonly Dictionary<string, SoundPlayer> Sounds = new Dictionary<string, SoundPlayer>();

    static Dictionary<string, byte[]> SoundData()
    {
        Dictionary<string, byte[]> d = new Dictionary<string, byte[]>();
        d["saving"] = Synth(0.22, 988, 50, 1319, 85);   // quick rising "blip-blip"  (~150 ms)
        d["start"]  = Synth(0.18, 1047, 70);            // soft high tick            (~70 ms)
        d["stop"]   = Synth(0.18, 587, 80);             // soft low tick             (~80 ms)
        d["warn"]   = Synth(0.20, 392, 55, 311, 80);    // falling "bonk"            (~150 ms)
        return d;
    }

    // Plucked sine tones: pairs of (frequency Hz, length ms), 12 ms gap between notes.
    static byte[] Synth(double amp, params double[] notes)
    {
        const int rate = 44100;
        List<short> pcm = new List<short>();
        for (int n = 0; n < notes.Length; n += 2)
        {
            double f = notes[n], sec = notes[n + 1] / 1000.0;
            int len = (int)(rate * sec);
            for (int i = 0; i < len; i++)
            {
                double t = (double)i / rate;
                double attack = Math.Min(1.0, t / 0.003);
                double decay = Math.Exp(-t / (sec / 3.0));
                double tail = Math.Min(1.0, (len - i) / (rate * 0.004));
                double v = amp * attack * decay * tail *
                           (Math.Sin(2 * Math.PI * f * t) + 0.18 * Math.Sin(4 * Math.PI * f * t));
                pcm.Add((short)(Math.Max(-1.0, Math.Min(1.0, v)) * 32767));
            }
            if (n + 2 < notes.Length) for (int i = 0; i < rate * 0.012; i++) pcm.Add(0);
        }
        MemoryStream ms = new MemoryStream();
        BinaryWriter w = new BinaryWriter(ms);
        w.Write(Encoding.ASCII.GetBytes("RIFF")); w.Write(36 + pcm.Count * 2);
        w.Write(Encoding.ASCII.GetBytes("WAVEfmt ")); w.Write(16);
        w.Write((short)1); w.Write((short)1); w.Write(rate); w.Write(rate * 2);
        w.Write((short)2); w.Write((short)16);
        w.Write(Encoding.ASCII.GetBytes("data")); w.Write(pcm.Count * 2);
        foreach (short x in pcm) w.Write(x);
        w.Flush();
        return ms.ToArray();
    }

    static void LoadSounds()
    {
        foreach (KeyValuePair<string, byte[]> kv in SoundData())
        {
            SoundPlayer p = new SoundPlayer(new MemoryStream(kv.Value));
            p.Load();
            Sounds[kv.Key] = p;
        }
    }

    static void Play(string kind)
    {
        SoundPlayer p;
        if (Sounds.TryGetValue(kind, out p)) { try { p.Play(); } catch { } }
    }

    // ------------------------------------------------------------------ window
    ClipToast()
    {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        TopMost = true;
        StartPosition = FormStartPosition.Manual;
        BackColor = Bg;
        DoubleBuffered = true;
        Opacity = 0;

        using (Graphics g = CreateGraphics()) s = g.DpiX / 96f;   // also creates the window handle
        Size = new Size((int)(BaseW * s), (int)(BaseH * s));
        using (GraphicsPath p = Rounded(new Rectangle(0, 0, Width, Height), (int)(BaseRadius * s))) Region = new Region(p);

        timer.Interval = 15;
        timer.Tick += OnTick;
    }

    protected override bool ShowWithoutActivation { get { return true; } }

    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams cp = base.CreateParams;
            // NOACTIVATE | TOOLWINDOW | TOPMOST | TRANSPARENT (click-through)
            cp.ExStyle |= 0x08000000 | 0x00000080 | 0x00000008 | 0x00000020;
            return cp;
        }
    }

    // Show a toast, or update the one on screen in place.
    void Present(string k, string t, string su, bool sound, bool show)
    {
        if (sound) Play(k);
        if (!show) return;

        kind = k; title = t; sub = su;
        holdMs = k == "saving" ? 8000 : 2600;   // "saving" waits to be replaced by "saved"

        if (!visible)
        {
            Rectangle scr = Screen.FromHandle(GetForegroundWindow()).Bounds;
            int m = (int)(EdgeMargin * s);
            Location = new Point(scr.Right - Width - m, scr.Top + m);
            skipFadeIn = false;
            Opacity = 0;
            ShowWindow(Handle, 4);   // SW_SHOWNOACTIVATE
            visible = true;
        }
        else skipFadeIn = true;      // already on screen: switch content without flicker

        SetWindowPos(Handle, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010);
        clock.Reset(); clock.Start();
        Invalidate();
        timer.Start();
    }

    void OnTick(object sender, EventArgs e)
    {
        long t = clock.ElapsedMilliseconds;
        int fin = skipFadeIn ? 0 : FadeIn;
        double o;
        if (t < fin) o = (double)t / fin;
        else if (t < fin + holdMs) o = 1.0;
        else if (t < fin + holdMs + FadeOut) o = 1.0 - (double)(t - fin - holdMs) / FadeOut;
        else
        {
            timer.Stop();
            Opacity = 0;
            ShowWindow(Handle, 0);   // SW_HIDE
            visible = false;
            return;
        }
        Opacity = 0.95 * o;
        if (kind == "saving") Invalidate();   // animate spinner
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        float angle = (float)((clock.ElapsedMilliseconds * 0.5) % 360);
        Draw(e.Graphics, Width, Height, s, kind, title, sub, false, angle);
    }

    static Color Accent(string kind)
    {
        if (kind == "start") return Color.FromArgb(231, 76, 60);
        if (kind == "stop") return Color.FromArgb(140, 146, 158);
        if (kind == "saving") return Color.FromArgb(52, 152, 219);
        if (kind == "saved") return Color.FromArgb(46, 204, 113);
        return Color.FromArgb(241, 196, 15);
    }

    static void Draw(Graphics g, int W, int H, float s, string kind, string title, string sub, bool fillBackground, float angle)
    {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = fillBackground ? TextRenderingHint.AntiAliasGridFit : TextRenderingHint.ClearTypeGridFit;
        Color accent = Accent(kind);

        using (GraphicsPath shape = Rounded(new Rectangle(0, 0, W - 1, H - 1), (int)(BaseRadius * s)))
        {
            using (SolidBrush bg = new SolidBrush(Bg)) g.FillPath(bg, shape);
            g.SetClip(shape);
            using (SolidBrush b = new SolidBrush(accent)) g.FillRectangle(b, 0, 0, 5 * s, H);
            g.ResetClip();
            using (Pen border = new Pen(Color.FromArgb(55, 56, 64), Math.Max(1f, s * 0.8f))) g.DrawPath(border, shape);
        }

        float cx = 30 * s, cy = H / 2f, r = 9 * s;
        using (SolidBrush b = new SolidBrush(accent))
        using (Pen pen = new Pen(Bg, 2.4f * s))
        {
            if (kind == "saving")
            {
                using (Pen ring = new Pen(Color.FromArgb(70, accent), 2.6f * s)) g.DrawEllipse(ring, cx - r, cy - r, r * 2, r * 2);
                using (Pen arc = new Pen(accent, 2.6f * s))
                {
                    arc.StartCap = arc.EndCap = LineCap.Round;
                    g.DrawArc(arc, cx - r, cy - r, r * 2, r * 2, angle, 110);
                }
            }
            else if (kind == "stop") g.FillRectangle(b, cx - r * 0.8f, cy - r * 0.8f, r * 1.6f, r * 1.6f);
            else g.FillEllipse(b, cx - r, cy - r, r * 2, r * 2);

            if (kind == "saved")
            {
                pen.StartCap = pen.EndCap = LineCap.Round;
                g.DrawLines(pen, new PointF[] {
                    new PointF(cx - r * 0.45f, cy + r * 0.02f),
                    new PointF(cx - r * 0.1f, cy + r * 0.38f),
                    new PointF(cx + r * 0.5f, cy - r * 0.35f) });
            }
            else if (kind == "warn")
            {
                using (Font f = new Font("Segoe UI", 12f * s, FontStyle.Bold, GraphicsUnit.Pixel))
                using (StringFormat c = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center })
                using (SolidBrush dark = new SolidBrush(Bg))
                    g.DrawString("!", f, dark, new RectangleF(cx - r, cy - r, r * 2, r * 2), c);
            }
        }

        using (Font f1 = new Font("Segoe UI Semibold", 14.7f * s, GraphicsUnit.Pixel))
        using (Font f2 = new Font("Segoe UI", 12f * s, GraphicsUnit.Pixel))
        using (SolidBrush white = new SolidBrush(Color.FromArgb(245, 245, 247)))
        using (SolidBrush grey = new SolidBrush(Color.FromArgb(165, 168, 178)))
        using (StringFormat fmt = new StringFormat())
        {
            fmt.Trimming = StringTrimming.EllipsisCharacter;
            fmt.FormatFlags = StringFormatFlags.NoWrap;
            fmt.LineAlignment = StringAlignment.Center;
            float x = 50 * s, w = W - x - 14 * s;
            if (string.IsNullOrEmpty(sub))
                g.DrawString(title, f1, white, new RectangleF(x, 0, w, H), fmt);
            else
            {
                g.DrawString(title, f1, white, new RectangleF(x, 8 * s, w, 26 * s), fmt);
                g.DrawString(sub, f2, grey, new RectangleF(x, 32 * s, w, 22 * s), fmt);
            }
        }
    }

    static GraphicsPath Rounded(Rectangle r, int rad)
    {
        int d = rad * 2;
        GraphicsPath p = new GraphicsPath();
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    // ------------------------------------------------------------------ server
    static void RunServer(int obsPid)
    {
        bool created;
        Mutex mutex = new Mutex(true, @"Local\OBSClipToastServer", out created);
        if (!created) return;   // already running

        LoadSounds();
        Application.EnableVisualStyles();
        ClipToast form = new ClipToast();
        Action quit = delegate { Application.ExitThread(); };

        if (obsPid > 0)
        {
            Thread watch = new Thread(delegate ()
            {
                try { Process.GetProcessById(obsPid).WaitForExit(); } catch { }
                try { form.BeginInvoke(quit); } catch { }
            });
            watch.IsBackground = true;
            watch.Start();
        }

        Thread listen = new Thread(delegate ()
        {
            while (true)
            {
                try
                {
                    using (NamedPipeServerStream pipe = new NamedPipeServerStream(PipeName, PipeDirection.In, 1))
                    {
                        pipe.WaitForConnection();
                        MemoryStream buf = new MemoryStream();
                        pipe.CopyTo(buf);
                        string[] f = Encoding.UTF8.GetString(buf.ToArray()).Split('\x1f');
                        if (f[0] == "quit") { form.BeginInvoke(quit); return; }
                        if (f.Length >= 5)
                        {
                            string k = f[0], t = f[1], su = f[2];
                            bool snd = f[3] == "1", show = f[4] == "1";
                            form.BeginInvoke((Action)delegate { form.Present(k, t, su, snd, show); });
                        }
                    }
                }
                catch { Thread.Sleep(50); }
            }
        });
        listen.IsBackground = true;
        listen.Start();

        Application.Run();
        GC.KeepAlive(mutex);
    }

    static void Send(string[] a)
    {
        string msg = string.Join("\x1f", a);
        using (NamedPipeClientStream c = new NamedPipeClientStream(".", PipeName, PipeDirection.Out))
        {
            c.Connect(1000);
            byte[] b = Encoding.UTF8.GetBytes(msg);
            c.Write(b, 0, b.Length);
        }
    }

    static void Render(string path, string kind, string title, string sub, float scale)
    {
        int w = (int)(BaseW * scale), h = (int)(BaseH * scale);
        using (Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb))
        {
            using (Graphics g = Graphics.FromImage(bmp))
            {
                g.Clear(Color.Transparent);
                Draw(g, w, h, scale, kind, title, sub, true, -90);
            }
            bmp.Save(path, ImageFormat.Png);
        }
    }

    [STAThread]
    static void Main(string[] a)
    {
        SetProcessDPIAware();
        string mode = a.Length > 0 ? a[0] : "";

        if (mode == "--server")
        {
            int pid = 0;
            if (a.Length > 1) int.TryParse(a[1], out pid);
            RunServer(pid);
        }
        else if (mode == "--send" && a.Length >= 6)
        {
            Send(new string[] { a[1], a[2], a[3], a[4], a[5] });
        }
        else if (mode == "--render" && a.Length >= 5)
        {
            float scale = a.Length > 5 ? float.Parse(a[5], System.Globalization.CultureInfo.InvariantCulture) : 2f;
            Render(a[1], a[2], a[3], a[4], scale);
        }
        else if (mode == "--wav" && a.Length >= 2)
        {
            Directory.CreateDirectory(a[1]);
            foreach (KeyValuePair<string, byte[]> kv in SoundData())
                File.WriteAllBytes(Path.Combine(a[1], kv.Key + ".wav"), kv.Value);
        }
    }
}
