using System.IO;
using System.Windows;
using Microsoft.Web.WebView2.Core;

namespace Tether.App;

public partial class MainWindow : Window
{
    private LocalBridgeServer? _bridge;

    public MainWindow()
    {
        InitializeComponent();
        Loaded += OnLoaded;
        Closing += OnClosing;
    }

    private async void OnLoaded(object sender, RoutedEventArgs e)
    {
        try
        {
            var wwwroot = Path.Combine(AppContext.BaseDirectory, "wwwroot");
            _bridge = new LocalBridgeServer(wwwroot, Dispatcher);
            _bridge.Start();

            var userDataFolder = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Tether",
                "WebView2");
            var env = await CoreWebView2Environment.CreateAsync(null, userDataFolder);
            await WebView.EnsureCoreWebView2Async(env);

            WebView.CoreWebView2.Settings.IsStatusBarEnabled = false;
            WebView.CoreWebView2.Settings.AreDefaultContextMenusEnabled = false;
            WebView.CoreWebView2.Settings.AreBrowserAcceleratorKeysEnabled = false;
            WebView.CoreWebView2.Settings.IsZoomControlEnabled = false;

            WebView.CoreWebView2.Navigate(_bridge.IndexUrl);
        }
        catch (Exception ex)
        {
            WebView.Visibility = Visibility.Collapsed;
            ErrorOverlay.Visibility = Visibility.Visible;
            ErrorText.Text =
                $"初始化 Microsoft Edge WebView2 失败：\n{ex.Message}\n\n" +
                "请确认系统已安装 Microsoft Edge WebView2 Runtime（Windows 10/11 通常已自带）。";
        }
    }

    private void OnClosing(object? sender, System.ComponentModel.CancelEventArgs e)
    {
        _bridge?.Dispose();
        _bridge = null;
    }
}
