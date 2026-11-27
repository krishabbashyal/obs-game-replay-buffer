// Small click-through overlay toast used by game_replay_buffer.lua.
//
// Show:   ClipToast.exe <start|stop|saved|warn> "<title>" "<subtitle>" "<wav path or empty>" <1=show | 0=sound only>
// Render: ClipToast.exe --render <out.png> <start|stop|saved|warn> "<title>" "<subtitle>" [scale]
//
// The toast never takes focus and lets clicks pass through, so it is safe to show over a game.
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.IO;
using System.Media;
using System.Runtime.InteropServices;
using System.Windows.Forms;

class ClipToast : Form
{
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);

    static readonly Color Bg = Color.FromArgb(22, 22, 26);
    const int BaseW = 330, BaseH = 64, BaseRadius = 12;

    readonly string kind, title, sub;
    readonly float s;
    readonly Timer timer = new Timer();
    readonly Stopwatch clock = new Stopwatch();

    ClipToast(string kind, string title, string sub)
    {
        this.kind = kind; this.title = title; this.sub = sub;
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        TopMost = true;
        StartPosition = FormStartPosition.Manual;
        BackColor = Bg;
        DoubleBuffered = true;
        Opacity = 0;

        using (Graphics g = CreateGraphics()) s = g.DpiX / 96f;
        int w = (int)(BaseW * s), h = (int)(BaseH * s), m = (int)(24 * s);
        Rectangle scr = Screen.FromHandle(GetForegroundWindow()).Bounds;
        Bounds = new Rectangle(scr.Right - w - m, scr.Top + m, w, h);
        using (GraphicsPath p = Rounded(new Rectangle(0, 0, w, h), (int)(BaseRadius * s))) Region = new Region(p);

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

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        SetWindowPos(Handle, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010);
        clock.Start();
        timer.Start();
    }

    void OnTick(object sender, EventArgs e)
    {
        long t = clock.ElapsedMilliseconds;
        double o;
        if (t < 150) o = t / 150.0;
        else if (t < 2600) o = 1.0;
        else if (t < 2950) o = 1.0 - (t - 2600) / 350.0;
        else { timer.Stop(); Close(); return; }
        Opacity = 0.95 * o;
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Draw(e.Graphics, Width, Height, s, kind, title, sub, false);
    }

    static Color Accent(string kind)
    {
        if (kind == "start") return Color.FromArgb(231, 76, 60);
        if (kind == "stop") return Color.FromArgb(140, 146, 158);
        if (kind == "saved") return Color.FromArgb(46, 204, 113);
        return Color.FromArgb(241, 196, 15);
    }

    static void Draw(Graphics g, int W, int H, float s, string kind, string title, string sub, bool fillBackground)
    {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = fillBackground ? TextRenderingHint.AntiAliasGridFit : TextRenderingHint.ClearTypeGridFit;
        Color accent = Accent(kind);

        using (GraphicsPath shape = Rounded(new Rectangle(0, 0, W - 1, H - 1), (int)(BaseRadius * s)))
        {
            if (fillBackground)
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
            if (kind == "stop") g.FillRectangle(b, cx - r * 0.8f, cy - r * 0.8f, r * 1.6f, r * 1.6f);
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
                using (Font f = new Font("Segoe UI", 9f * s, FontStyle.Bold, GraphicsUnit.Point))
                using (StringFormat c = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center })
                using (SolidBrush dark = new SolidBrush(Bg))
                    g.DrawString("!", f, dark, new RectangleF(cx - r, cy - r, r * 2, r * 2), c);
            }
        }

        // Fonts are sized in pixels so the same code works on screen and in --render mode.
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

    static void Render(string path, string kind, string title, string sub, float scale)
    {
        int w = (int)(BaseW * scale), h = (int)(BaseH * scale);
        using (Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb))
        {
            using (Graphics g = Graphics.FromImage(bmp))
            {
                g.Clear(Color.Transparent);
                Draw(g, w, h, scale, kind, title, sub, true);
            }
            bmp.Save(path, ImageFormat.Png);
        }
    }

    [STAThread]
    static void Main(string[] a)
    {
        SetProcessDPIAware();

        if (a.Length >= 5 && a[0] == "--render")
        {
            float scale = a.Length > 5 ? float.Parse(a[5], System.Globalization.CultureInfo.InvariantCulture) : 2f;
            Render(a[1], a[2], a[3], a[4], scale);
            return;
        }

        string kind  = a.Length > 0 ? a[0] : "warn";
        string title = a.Length > 1 ? a[1] : "";
        string sub   = a.Length > 2 ? a[2] : "";
        string sound = a.Length > 3 ? a[3] : "";
        bool show    = a.Length > 4 ? a[4] != "0" : true;

        // The newest toast replaces any older one still on screen.
        Process me = Process.GetCurrentProcess();
        foreach (Process p in Process.GetProcessesByName(me.ProcessName))
            if (p.Id != me.Id) { try { p.Kill(); } catch { } }

        SoundPlayer player = null;
        if (sound.Length > 0 && File.Exists(sound))
        {
            try { player = new SoundPlayer(sound); if (show) player.Play(); else player.PlaySync(); } catch { }
        }
        if (!show) return;

        Application.EnableVisualStyles();
        Application.Run(new ClipToast(kind, title, sub));
        GC.KeepAlive(player);
    }
}
