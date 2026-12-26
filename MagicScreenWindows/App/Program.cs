using System.Diagnostics;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Controls.Primitives;
using Avalonia.Controls.Shapes;
using Avalonia.Input.Platform;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Styling;
using Avalonia.Themes.Fluent;
using Avalonia.Threading;

namespace MagicScreen;

static class Program
{
    public static EventWaitHandle Bell = null!;
    [STAThread] static int Main(string[] a)
    {
        // Only one copy at a time; opening it again shows the window of the first.
        Bell = new EventWaitHandle(false, EventResetMode.AutoReset, "nhajuly.MagicScreen", out var first); if (!first) { Bell.Set(); return 0; }
        AppDomain.CurrentDomain.UnhandledException += (_, e) => Log.Note("stopped: " + e.ExceptionObject);
        Log.Note($"Magic Screen 0.6 on {Environment.OSVersion.VersionString}");
        return AppBuilder.Configure<App>().UsePlatformDetect().StartWithClassicDesktopLifetime(a, ShutdownMode.OnExplicitShutdown);
    }
}
public class App : Application
{
    public override void Initialize() => Styles.Add(Look.Theme());
    public override void OnFrameworkInitializationCompleted()
    {
        if (ApplicationLifetime is not IClassicDesktopStyleApplicationLifetime d) return;
        var finder = new Finder(); var s = new Session(new Pc(), Saved.Load(), a => Dispatcher.UIThread.Post(a), () => [.. Cable.Find(), .. AndroidCable.Find(), .. finder.Found], Session.Reach);
        var w = new MainWindow(s); using (var i = typeof(App).Assembly.GetManifestResourceStream("AppIcon.ico")) if (i != null) w.Icon = new(i);
        NativeMenuItem Item(string t, Action a) { var m = new NativeMenuItem(t); m.Click += (_, _) => a(); return m; }
        void Front() { w.Show(); w.WindowState = WindowState.Normal; w.Activate(); }
        TrayIcon tray = null!; tray = new TrayIcon { ToolTipText = "Magic Screen", Icon = w.Icon, IsVisible = true, Menu = new NativeMenu { Items = { Item("Open Magic Screen", Front), Item("Disconnect", s.Stop), new NativeMenuItemSeparator(), Item("Quit", () => { w.Quitting = true; s.Quit(); finder.Dispose(); tray.Dispose(); d.Shutdown(); }) } } }; tray.Clicked += (_, _) => Front();
        d.ShutdownRequested += (_, _) => { w.Quitting = true; s.Quit(); };
        var t = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1.5) }; t.Tick += (_, _) => s.Tick(); t.Start(); s.Start(); Front();
        new Thread(() => { while (Program.Bell.WaitOne()) Dispatcher.UIThread.Post(Front); }) { IsBackground = true }.Start();
        base.OnFrameworkInitializationCompleted();
    }
}
public static class Look
{
    public static readonly Color Blue = Color.Parse("#295CF2");
    public static readonly FontFamily Title = new("Segoe UI Variable Display, Segoe UI, Helvetica Neue, Arial"), Text = new("Segoe UI Variable Text, Segoe UI, Helvetica Neue, Arial"), Mono = new("Cascadia Mono, Consolas, Menlo");
    public static FluentTheme Theme() { var t = new FluentTheme(); foreach (var v in new[] { ThemeVariant.Light, ThemeVariant.Dark }) t.Palettes[v] = v == ThemeVariant.Dark ? new ColorPaletteResources { Accent = Blue, RegionColor = Color.Parse("#0B0D12"), BaseLow = Color.Parse("#1D222C") } : new ColorPaletteResources { Accent = Blue, RegionColor = Color.Parse("#F7F8FB"), BaseLow = Color.Parse("#E3E8F1") }; return t; }
}

/// <summary>The one window. It is drawn again whenever something changes.</summary>
public sealed class MainWindow : Window
{
    readonly Session s; public bool Quitting; string? told; bool checking;
    public MainWindow(Session session)
    {
        s = session; Title = "Magic Screen"; Width = 440; Height = 540; CanResize = false; FontFamily = Look.Text; WindowStartupLocation = WindowStartupLocation.CenterScreen;
        s.Changed += Draw; ActualThemeVariantChanged += (_, _) => Draw(); Closing += (_, e) => { if (!Quitting) { e.Cancel = true; Hide(); } }; Draw();
    }
    bool Dark => ActualThemeVariant == ThemeVariant.Dark; IBrush Soft => new SolidColorBrush(Color.Parse(Dark ? "#A3ABBC" : "#5B6475")); IBrush Tint => new SolidColorBrush(Color.Parse(Dark ? "#7DA4FF" : "#295CF2"));
    TextBlock Words(string t, double size = 14, IBrush? c = null) => new() { Text = t, FontSize = size, Foreground = c ?? Soft, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center, LineHeight = size * 1.45 };
    TextBlock Head(string t) => new() { Text = t, FontSize = 25, FontWeight = FontWeight.SemiBold, FontFamily = Look.Title, TextAlignment = TextAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center, TextWrapping = TextWrapping.Wrap };
    static Button B(string t, Action a, bool main = false, bool link = false)
    {
        var b = new Button { Content = t, HorizontalAlignment = HorizontalAlignment.Center, HorizontalContentAlignment = HorizontalAlignment.Center, Padding = new(18, 8), CornerRadius = new(8), MinHeight = 36 }; if (main) b.Classes.Add("accent"); if (link) { b.Background = Brushes.Transparent; b.Padding = new(8, 4); b.MinHeight = 28; b.FontSize = 13; } b.Click += (_, _) => a(); return b;
    }
    static void Web(string u) { try { Process.Start(new ProcessStartInfo(u) { UseShellExecute = true }); } catch (Exception e) { Log.Note("opening: " + e.Message); } }
    Control Picture(bool on)
    {
        var line = on ? Tint : Soft; var c = new Canvas { Width = 92, Height = 62, HorizontalAlignment = HorizontalAlignment.Center };
        void Box(double x, double y, double w, double h, double r, IBrush? fill) { var e = new Border { Width = w, Height = h, CornerRadius = new(r), BorderBrush = line, BorderThickness = new(2), Background = fill }; Canvas.SetLeft(e, x); Canvas.SetTop(e, y); c.Children.Add(e); }
        Box(2, 2, 70, 46, 7, null); Box(46, 18, 44, 34, 6, on ? Tint : new SolidColorBrush(Dark ? Color.Parse("#23262E") : Color.Parse("#F3F5F9"))); return c;
    }
    static StackPanel Row(params Control[] c) { var p = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, HorizontalAlignment = HorizontalAlignment.Center }; p.Children.AddRange(c); return p; }

    void Draw()
    {
        var p = new StackPanel { Spacing = 14, VerticalAlignment = VerticalAlignment.Center, Margin = new(30, 18) }; p.Children.Add(Picture(s.Step == Step.On)); void Add(params Control[] c) => p.Children.AddRange(c);
        var wait = new ProgressBar { IsIndeterminate = true, Width = 120, MinWidth = 60, HorizontalAlignment = HorizontalAlignment.Center };
        switch (s.Step)
        {
            case Step.NeedsDriver:
                Add(Head("One thing first"), Words("Windows can't add an extra screen by itself. A free, open-source display driver does that. It is made by other people, and Windows asks before installing it."),
                    B("Get the display driver", () => Web("https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/latest"), true), Words("Open the downloaded app, choose Download & install, then come back.", 13), B("I've installed it", () => s.CheckDriver(false)), B("Try without it, and copy this screen", () => s.CheckDriver(true), link: true)); break;
            case Step.Looking:
                if (s.WebUrl is { } url)
                {
                    Add(Head("Browser Receiver"), Words("Open this link in any browser (Huawei MatePad, HarmonyOS, Linux, ChromeOS) on the same Wi-Fi."));
                    var box = new Border { Background = new SolidColorBrush(Color.Parse(Dark ? "#171B24" : "#EAEEF7")), CornerRadius = new(8), Padding = new(12, 10), Child = new TextBlock { Text = url, FontFamily = Look.Mono, FontSize = 12.5, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center } };
                    Add(box, Row(B("Back", s.StopWeb), B("Copy link", async () => { if (Clipboard is { } c) await c.SetTextAsync(url); told = "Link copied."; Draw(); }, true)));
                    break;
                }
                Add(Head("Choose your screen"), Words("Open Magic Screen on your iPad, iPhone, or Android tablet or phone. Use the same Wi-Fi. An iPad or iPhone can also use a USB cable.")); if (s.Pads.Count == 0) Add(wait, Words("Looking for devices", 13));
                foreach (var d in s.Pads)
                {
                    var g = new Grid { ColumnDefinitions = new("*,Auto") }; var n = new TextBlock { Text = d.Name, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center }; var go = new TextBlock { Text = "Connect", Foreground = Tint, Margin = new(12, 0, 0, 0) }; Grid.SetColumn(go, 1); g.Children.Add(n); g.Children.Add(go);
                    var b = new Button { Content = g, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, Padding = new(14, 11), CornerRadius = new(10) }; b.Click += (_, _) => s.Connect(d); Add(b);
                }
                Add(B("Connect via Browser / Huawei MatePad…", s.StartWeb, link: true));
                if (s.Mirror) Add(B("Make it a real extra screen", s.WantDriver, link: true));
                break;
            case Step.Connecting: Add(Head("Connecting"), Words($"Reaching {s.Device}."), wait, B("Cancel", s.Stop)); break;
            case Step.Compare:
                Add(Head("Same code?"), Words(s.Agreed ? $"Now tap Connect on {s.Device}." : $"Check that {s.Device} shows this code. You only do this once."), new TextBlock { Text = s.Code, FontSize = 40, FontFamily = Look.Mono, HorizontalAlignment = HorizontalAlignment.Center });
                var ok = B("Codes match", s.Agree, true); ok.IsEnabled = !s.Agreed; ok.IsDefault = true; Add(Row(B("Cancel", s.Stop), ok)); break;
            case Step.On:
                var mirror = s.Mirror; Add(Head("Connected"), Words(mirror ? $"{s.Device} shows a copy of this screen." : $"{s.Device} is now an extra screen. Drag windows onto it."), Words(s.OnCable ? "USB cable, lowest delay" : s.OnWeb ? "Browser (WebSocket)" : "Wi-Fi", 13, s.OnCable ? Tint : null));
                if (!mirror) { var sizes = new[] { "Larger", "Standard", "More space" }.Select((t, i) => { var b = new RadioButton { Content = t, IsChecked = s.Saved.Size == i, GroupName = "size" }; b.IsCheckedChanged += (_, _) => { if (b.IsChecked == true) s.SetSize(i); }; return (Control)b; }).ToArray(); Add(Row(sizes)); }
                if (!s.OnWeb)
                {
                    var light = new Slider { Minimum = 0, Maximum = 1, Value = s.Light, Width = 230 }; Avalonia.Automation.AutomationProperties.SetName(light, "Brightness of " + s.Device); light.PropertyChanged += (_, e) => { if (e.Property == RangeBase.ValueProperty) s.SetLight(light.Value); };
                    var lab = Words("Brightness", 13); lab.VerticalAlignment = VerticalAlignment.Center; Add(Row(lab, light));
                }
                Add(Words("Tap to click, swipe to scroll. Hold for a right-click, or hold and move to drag.", 13)); if (!mirror) Add(B("Arrange screens", () => Web("ms-settings:display"), link: true)); Add(B("Disconnect", s.Stop)); break;
            case Step.Returning: Add(Head("Reconnecting"), Words($"Open Magic Screen on {s.Device}."), wait, B("Cancel", s.Stop)); break;
        }
        if (s.Problem is { } bad) Add(Words(bad, 13, new SolidColorBrush(Color.Parse(Dark ? "#FFB65C" : "#A85A00"))));
        var foot = new StackPanel { Spacing = 2, Margin = new(20, 0, 20, 12), VerticalAlignment = VerticalAlignment.Bottom }; if (told != null) foot.Children.Add(Words(told, 12.5));
        if (s.Step is Step.NeedsDriver or Step.Looking or Step.On)
        {
            var test = B(checking ? "Checking…" : "Check this PC", () => { checking = true; told = null; Draw(); Task.Run(Check.Run).ContinueWith(t => Dispatcher.UIThread.Post(() => { checking = false; told = t.Result; Draw(); })); }, link: true); test.IsEnabled = !checking;
            var copy = B("Copy report", async () => { if (Clipboard is { } c) await c.SetTextAsync(Log.All); told = "Copied. Paste it in a message to me."; Draw(); }, link: true); foot.Children.Add(s.Step == Step.On ? Row(copy) : Row(test, copy));
        }
        var all = new Grid { RowDefinitions = new("*,Auto") }; var scroll = new ScrollViewer { Content = p, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled }; all.Children.Add(scroll); Grid.SetRow(foot, 1); all.Children.Add(foot); Content = all;
    }
}
