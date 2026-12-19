using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Windows;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Tether.App;

/// <summary>
/// Bidirectional Windows clipboard monitor and applier (Text + PNG Image) with
/// Win32 `GetClipboardSequenceNumber()` zero-CPU change detection and SHA-256 echo-loop prevention.
/// </summary>
internal sealed class ClipboardSync : IDisposable
{
    public const byte KindText = 1;
    public const byte KindImage = 2;
    private const int MaxTextBytes = 512 * 1024;
    private const int MaxImageBytes = 1_500 * 1024;

    [DllImport("user32.dll")]
    private static extern uint GetClipboardSequenceNumber();

    private readonly Dispatcher _dispatcher;
    private readonly Action<byte, byte[]> _onLocalChanged;
    private readonly DispatcherTimer _timer;
    private bool _enabled;
    private uint _lastSeq;
    private string? _lastSignature;

    public ClipboardSync(Dispatcher dispatcher, Action<byte, byte[]> onLocalChanged)
    {
        _dispatcher = dispatcher;
        _onLocalChanged = onLocalChanged;
        _timer = new DispatcherTimer(TimeSpan.FromMilliseconds(350), DispatcherPriority.Background, (_, _) => PollIfChanged(force: false), dispatcher);
        _timer.Stop();
    }

    public void SetEnabled(bool enabled, bool pushNow = false)
    {
        _dispatcher.BeginInvoke(() =>
        {
            _enabled = enabled;
            if (enabled)
            {
                _lastSeq = GetClipboardSequenceNumber();
                _timer.Start();
                if (pushNow) PollIfChanged(force: true);
            }
            else
            {
                _timer.Stop();
            }
        });
    }

    public void FlushNowIfChanged()
    {
        _dispatcher.BeginInvoke(() => PollIfChanged(force: false));
    }

    public void ApplyFromRemote(byte kind, byte[] data)
    {
        if (data.Length == 0) return;
        _dispatcher.BeginInvoke(() =>
        {
            if (!_enabled) return;
            var sig = $"{kind}:{Convert.ToHexString(SHA256.HashData(data))}";
            if (sig == _lastSignature) return;

            try
            {
                if (kind == KindText)
                {
                    var text = Encoding.UTF8.GetString(data);
                    if (string.IsNullOrEmpty(text)) return;
                    Clipboard.SetText(text, TextDataFormat.UnicodeText);
                }
                else if (kind == KindImage)
                {
                    using var ms = new MemoryStream(data);
                    var bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    bmp.StreamSource = ms;
                    bmp.EndInit();
                    bmp.Freeze();
                    Clipboard.SetImage(bmp);
                }
                else
                {
                    return;
                }
                _lastSignature = sig;
                _lastSeq = GetClipboardSequenceNumber();
            }
            catch
            {
                // Clipboard can momentarily be locked by another Windows process
            }
        });
    }

    private void PollIfChanged(bool force)
    {
        if (!_enabled) return;
        uint seq = GetClipboardSequenceNumber();
        if (!force && seq == _lastSeq) return;
        _lastSeq = seq;

        try
        {
            if (Clipboard.ContainsText(TextDataFormat.UnicodeText))
            {
                var text = Clipboard.GetText(TextDataFormat.UnicodeText);
                if (!string.IsNullOrEmpty(text))
                {
                    var utf8 = Encoding.UTF8.GetBytes(text);
                    if (utf8.Length <= MaxTextBytes)
                    {
                        EmitIfNew(KindText, utf8);
                        return;
                    }
                }
            }

            if (Clipboard.ContainsImage() && !Clipboard.ContainsFileDropList())
            {
                var img = Clipboard.GetImage();
                if (img != null)
                {
                    var encoded = EncodeBitmap(img);
                    if (encoded != null)
                    {
                        EmitIfNew(KindImage, encoded);
                    }
                }
            }
        }
        catch
        {
            // Ignore transient clipboard lock
        }
    }

    private void EmitIfNew(byte kind, byte[] payload)
    {
        var sig = $"{kind}:{Convert.ToHexString(SHA256.HashData(payload))}";
        if (sig == _lastSignature) return;
        _lastSignature = sig;
        _onLocalChanged(kind, payload);
    }

    private static byte[]? EncodeBitmap(BitmapSource src)
    {
        var pngEnc = new PngBitmapEncoder();
        pngEnc.Frames.Add(BitmapFrame.Create(src));
        using (var ms = new MemoryStream())
        {
            pngEnc.Save(ms);
            if (ms.Length <= MaxImageBytes) return ms.ToArray();
        }

        var jpgEnc = new JpegBitmapEncoder { QualityLevel = 82 };
        jpgEnc.Frames.Add(BitmapFrame.Create(src));
        using (var ms = new MemoryStream())
        {
            jpgEnc.Save(ms);
            if (ms.Length <= MaxImageBytes) return ms.ToArray();
        }
        return null;
    }

    public void Dispose()
    {
        _dispatcher.BeginInvoke(() =>
        {
            _enabled = false;
            _timer.Stop();
        });
    }
}
