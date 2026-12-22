using System;
using System.Drawing;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using System.IO;
using System.Collections.Generic;
using System.Text;
using Wpf = System.Windows;
using Controls = System.Windows.Controls;
using Interop = System.Windows.Interop;

// FileSystemWatcher callbacks run outside the PowerShell runspace. Coalesce
// paths here and let the UI dispatcher consume them on its own thread.
public sealed class SessionChanges : IDisposable
{
    readonly FileSystemWatcher watcher;
    readonly HashSet<string> paths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
    readonly HashSet<string> replacements = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
    public volatile bool Failed;

    public SessionChanges(string directory)
    {
        watcher = new FileSystemWatcher(directory, "*.jsonl");
        watcher.IncludeSubdirectories = true;
        watcher.NotifyFilter = NotifyFilters.FileName | NotifyFilters.Size | NotifyFilters.LastWrite;
        watcher.Changed += Changed;
        watcher.Created += Changed;
        watcher.Renamed += Changed;
        watcher.Error += delegate { Failed = true; };
        try { watcher.EnableRaisingEvents = true; }
        catch { watcher.Dispose(); throw; }
    }
    void Changed(object sender, FileSystemEventArgs e)
    {
        lock (paths) {
            if (paths.Count >= 256) Failed = true;
            else {
                paths.Add(e.FullPath);
                if (e.ChangeType != WatcherChangeTypes.Changed) replacements.Add(e.FullPath);
            }
        }
    }
    public string[] Drain(System.Collections.IDictionary cursors)
    {
        lock (paths) {
            // A replacement at the same path can inherit its creation time on NTFS.
            foreach (string path in replacements) cursors.Remove(path);
            replacements.Clear();
            var result = new string[paths.Count];
            paths.CopyTo(result);
            paths.Clear();
            return result;
        }
    }
    public void Dispose() { watcher.Dispose(); }
}

// Keep byte offsets, never conversation text. Re-read an unterminated final
// line on the next append, including when a UTF-8 character was split.
public sealed class SessionTail
{
    public long Offset { get; private set; }
    public bool Creator { get; set; }
    public long Created { get; private set; }
    public bool CanResume(FileStream stream, long created)
    {
        return Offset > 0 && Created == created && stream.Length > Offset;
    }
    public string[] Read(FileStream stream, long created, bool resume)
    {
        long end = stream.Length;
        long start = resume ? Offset : Math.Max(0, end-524288);
        start = Math.Max(start, end-4194304);
        stream.Position = start;
        bool skip = start > 0 && (!resume || start != Offset);
        var bytes = new byte[(int)(end-start)];
        int n = 0;
        while (n < bytes.Length) {
            int read = stream.Read(bytes,n,bytes.Length-n);
            if (read == 0) throw new EndOfStreamException();
            n += read;
        }
        int last = Array.LastIndexOf(bytes,(byte)10);
        Offset = last < 0 && skip ? 0 : start + last + 1;
        Created = created;
        int begin = skip ? Array.IndexOf(bytes,(byte)10)+1 : 0;
        if (skip && begin == 0) return new string[0];
        return Encoding.UTF8.GetString(bytes,begin,n-begin).Split('\n');
    }
}

// Both windows keep a whole number of rows. The viewport can also be sized
// by Windows (maximize, snap, DPI changes), independently of WM_SIZING.
public sealed class CardPager
{
    readonly Wpf.Window owner;
    readonly Wpf.FrameworkElement viewport;
    readonly Controls.StackPanel rows;
    readonly int pitch;
    readonly Controls.Panel pager;
    readonly Controls.TextBlock range;
    Interop.HwndSource source;
    public bool Locked { get; set; }
    public int First { get; private set; }
    public int Capacity { get; private set; }

    public CardPager(Wpf.Window window, Controls.StackPanel panel, int rowHeight)
    {
        owner = window;
        rows = panel;
        pitch = rowHeight;
        viewport = (Wpf.FrameworkElement)panel.Parent;
        pager = window.FindName("Pager") as Controls.Panel;
        range = window.FindName("Range") as Controls.TextBlock;
        viewport.SizeChanged += delegate { Refresh(); };
        viewport.PreviewMouseWheel += (s,e) => {
            if (e.Delta != 0) Move(e.Delta > 0 ? -1 : 1);
            e.Handled = true;
        };
        window.KeyDown += (s,e) => {
            if (e.Key == Wpf.Input.Key.PageDown || e.Key == Wpf.Input.Key.PageUp) {
                TurnPage(e.Key == Wpf.Input.Key.PageDown ? 1 : -1);
                e.Handled = true;
            }
        };
        window.SourceInitialized += delegate {
            source = Interop.HwndSource.FromHwnd(new Interop.WindowInteropHelper(window).Handle);
            source.AddHook(Filter);
        };
    }

    double Scale {
        get { return source == null || source.CompositionTarget == null ? 1 : source.CompositionTarget.TransformToDevice.M22; }
    }
    public void Move(int delta) { First += delta; Refresh(); }

    public void TurnPage(int direction)
    {
        if (Capacity < 1) return;
        // Align to the next page boundary after a single-row wheel movement.
        // The last view may overlap the preceding one to keep all slots filled.
        int target = direction > 0 ? First / Capacity + 1 : Math.Max(0, First - 1) / Capacity;
        First = target * Capacity;
        Refresh();
    }

    public void Refresh()
    {
        int count = rows.Children.Count;
        double scale = Scale;
        double step = Math.Round(pitch * scale);
        double available = owner.SizeToContent == Wpf.SizeToContent.Height
            ? viewport.MaxHeight : viewport.ActualHeight;
        if (available <= 0) available = viewport.MaxHeight;
        Capacity = double.IsInfinity(available) ? Math.Max(1,count) :
            Math.Max(1,(int)Math.Floor((available * scale + 0.5) / step));
        First = Math.Max(0, Math.Min(First, count - Capacity));
        int last = Math.Min(count,First + Capacity);
        for (int i=0; i<count; i++) {
            var row = (Wpf.FrameworkElement)rows.Children[i];
            row.Height = step / scale - row.Margin.Top - row.Margin.Bottom;
            row.Visibility = i >= First && i < last ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
        }
        if (pager != null) {
            pager.Visibility = count > Capacity ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
            pager.Children[0].IsEnabled = First > 0;
            pager.Children[2].IsEnabled = last < count;
            int pages = (count + Capacity - 1) / Capacity;
            int page = last == count ? pages : First / Capacity + 1;
            string position = First % Capacity == 0 || last == count
                ? String.Format("第 {0} / {1} 页", page, pages)
                : String.Format("第 {0}–{1} 个", First+1, last);
            range.Text = position + (last < count
                ? String.Format("   ·   下方还有 {0} 个账号", count-last)
                : "   ·   已到末页");
        }
    }

    // Count physical pixels per card so fractional scaling never loses the last row.
    public int Snap(int height, int frame, double scale)
    {
        int step = (int)Math.Round(pitch * scale);
        int slots = Math.Min(rows.Children.Count, (height - frame) / step);
        return frame + Math.Max(1, slots) * step;
    }

    public void Fit()
    {
        if (!owner.IsVisible || owner.WindowState != Wpf.WindowState.Normal || viewport.ActualHeight <= 0) return;
        double scale = Scale;
        int height = (int)Math.Round(owner.ActualHeight * scale);
        int frame = height - (int)Math.Round(viewport.ActualHeight * scale);
        owner.MinHeight = Snap(0,frame,scale) / scale;
        owner.Height = Snap(height,frame,scale) / scale;
    }

    IntPtr Filter(IntPtr hwnd, int message, IntPtr edge, IntPtr data, ref bool handled)
    {
        if (message == 0x112 && Locked) { // WM_SYSCOMMAND
            long command = edge.ToInt64() & 0xfff0;
            if (command == 0xf010 || command == 0xf000) handled = true;
        }
        if (message != 0x214 || edge.ToInt64() < 3 || viewport.ActualHeight <= 0) return IntPtr.Zero;
        // WM_SIZING: preserve the opposite edge, including on corner drags.
        double scale = Scale;
        int frame = (int)Math.Round((owner.ActualHeight - viewport.ActualHeight) * scale);
        int top = Marshal.ReadInt32(data,4), bottom = Marshal.ReadInt32(data,12);
        int height = Snap(bottom-top,frame,scale);
        if (edge.ToInt64() <= 5) Marshal.WriteInt32(data,4,bottom-height);
        else Marshal.WriteInt32(data,12,top+height);
        handled = true;
        return new IntPtr(1);
    }
}

public static class ManagerShell
{
    // Optional desktop blur. The WPF surface supplies the tint and still works
    // with per-pixel transparency when the compositor doesn't support blur.
    [StructLayout(LayoutKind.Sequential)]
    private struct AccentPolicy {
        public int State, Flags, Color, Animation;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct CompositionData {
        public int Attribute;
        public IntPtr Data;
        public int Size;
    }

    [DllImport("user32.dll")]
    private static extern bool SetWindowCompositionAttribute(IntPtr window, ref CompositionData data);

    public static bool EnableBoardBlur(IntPtr handle) {
        var policy = new AccentPolicy { State = 3 }; // ACCENT_ENABLE_BLURBEHIND
        int size = Marshal.SizeOf(typeof(AccentPolicy));
        var data = new CompositionData { Attribute = 19, Size = size, Data = Marshal.AllocHGlobal(size) };
        try {
            Marshal.StructureToPtr(policy, data.Data, false);
            return SetWindowCompositionAttribute(handle, ref data);
        } catch (EntryPointNotFoundException) {
            return false;
        } finally {
            Marshal.FreeHGlobal(data.Data);
        }
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);

    [StructLayout(LayoutKind.Sequential)]
    private struct IconIdentifier
    {
        public uint Size;
        public IntPtr Window;
        public uint Id;
        public Guid Guid;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Bounds { public int Left, Top, Right, Bottom; }

    [DllImport("shell32.dll", ExactSpelling = true)]
    private static extern int Shell_NotifyIconGetRect(ref IconIdentifier icon, out Bounds rect);

    public static Rectangle IconBounds(NotifyIcon icon)
    {
        if (icon == null || !icon.Visible) return Rectangle.Empty;
        // WinForms on .NET Framework does not expose the icon's HWND and ID publicly.
        const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
        var id = typeof(NotifyIcon).GetField("id", flags);
        var window = typeof(NotifyIcon).GetField("window", flags);
        if (id == null || window == null) return Rectangle.Empty;
        var host = window.GetValue(icon) as NativeWindow;
        if (host == null || host.Handle == IntPtr.Zero) return Rectangle.Empty;
        IconIdentifier key = new IconIdentifier {
            Size = (uint)Marshal.SizeOf(typeof(IconIdentifier)),
            Window = host.Handle, Id = (uint)(int)id.GetValue(icon)
        };
        Bounds r;
        if (Shell_NotifyIconGetRect(ref key, out r) < 0 || r.Right <= r.Left || r.Bottom <= r.Top)
            return Rectangle.Empty;
        return Rectangle.FromLTRB(r.Left, r.Top, r.Right, r.Bottom);
    }
}
