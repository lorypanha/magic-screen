using System.Runtime.InteropServices;
using SharpGen.Runtime;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;
using Vortice.MediaFoundation;

namespace MagicScreen;

/// <summary>Reads one screen and compresses it on the graphics chip. The picture never leaves the chip until it is small. Used from one thread.</summary>
public sealed unsafe class ScreenVideo : IVideo
{
    const int Pool = 6;
    readonly List<IDisposable> mine = []; readonly ID3D11Device device; readonly ID3D11DeviceContext context; readonly ID3D11VideoContext vc; readonly ID3D11VideoProcessor converter;
    readonly IDXGIOutputDuplication dup; readonly ID3D11Texture2D copy; readonly ID3D11VideoProcessorInputView copyView; readonly ID3D11Texture2D[] nv = new ID3D11Texture2D[Pool]; readonly ID3D11VideoProcessorOutputView[] nvView = new ID3D11VideoProcessorOutputView[Pool];
    readonly Encoder encoder; int at = -1; public int Width { get; } public int Height { get; }

    /// <param name="screen">Windows' own name for it, such as \\.\DISPLAY2</param>
    /// <param name="longest">The device's longer side in pixels. More would be wasted.</param>
    public ScreenVideo(string screen, int longest, bool avc = false, int maxW = 0, int maxH = 0)
    {
        try
        {
            using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>(); IDXGIAdapter1? card = null; IDXGIOutput? output = null;
            for (uint i = 0; output == null && factory.EnumAdapters1(i, out var a).Success; i++)
            {
                for (uint j = 0; output == null && a.EnumOutputs(j, out var o).Success; j++) if (o.Description.DeviceName.TrimEnd('\0') == screen) output = o; else o.Dispose();
                if (output != null) card = a; else a.Dispose();
            }
            if (output == null || card == null) throw new LostException("not there yet: " + screen);
            Keep(output); Keep(card); Log.Note($"screen {screen} on {card.Description1.Description.TrimEnd('\0')}");
            D3D11.D3D11CreateDevice(card, DriverType.Unknown, DeviceCreationFlags.BgraSupport | DeviceCreationFlags.VideoSupport, null!, out device!, out context!).CheckError(); Keep(context); Keep(device);
            using (var m = device.QueryInterface<ID3D11Multithread>()) m.SetMultithreadProtected(true);
            var o1 = Keep(output.QueryInterface<IDXGIOutput1>());
            try { dup = Keep(o1.DuplicateOutput(device)); } catch (SharpGenException e) { throw new LostException("no access: " + e.ResultCode); }
            int w = (int)dup.Description.ModeDescription.Width, h = (int)dup.Description.ModeDescription.Height; var k = Math.Min(1, longest / (double)Math.Max(w, h));
            (Width, Height) = Session.FitSize(Math.Max(16, (int)(w * k) & ~1), Math.Max(16, (int)(h * k) & ~1), maxW, maxH);
            Log.Note($"picture {w}x{h}, sent as {Width}x{Height}{(avc ? " (H.264)" : "")}");
            copy = Keep(device.CreateTexture2D(Desc(w, h, Format.B8G8R8A8_UNorm, BindFlags.RenderTarget | BindFlags.ShaderResource)));
            var vd = Keep(device.QueryInterface<ID3D11VideoDevice>()); vc = Keep(context.QueryInterface<ID3D11VideoContext>());
            var list = Keep(vd.CreateVideoProcessorEnumerator(new VideoProcessorContentDescription { InputFrameFormat = VideoFrameFormat.Progressive, InputFrameRate = new(60, 1), InputWidth = (uint)w, InputHeight = (uint)h, OutputFrameRate = new(60, 1), OutputWidth = (uint)Width, OutputHeight = (uint)Height, Usage = VideoUsage.OptimalSpeed }));
            converter = Keep(vd.CreateVideoProcessor(list, 0));
            vc.VideoProcessorSetStreamFrameFormat(converter, 0, VideoFrameFormat.Progressive); vc.VideoProcessorSetStreamAutoProcessingMode(converter, 0, false);
            vc.VideoProcessorSetStreamColorSpace(converter, 0, new VideoProcessorColorSpace { Usage = 0, RGB_Range = 0 });          // full range RGB in
            vc.VideoProcessorSetOutputColorSpace(converter, new VideoProcessorColorSpace { Usage = 0, YCbCr_Matrix = 1, Nominal_Range = 1 });          // HD video colors out
            copyView = Keep(vd.CreateVideoProcessorInputView(copy, list, new VideoProcessorInputViewDescription { ViewDimension = VideoProcessorInputViewDimension.Texture2D }));
            for (var i = 0; i < Pool; i++) { nv[i] = Keep(device.CreateTexture2D(Desc(Width, Height, Format.NV12, BindFlags.RenderTarget))); nvView[i] = Keep(vd.CreateVideoProcessorOutputView(nv[i], list, new VideoProcessorOutputViewDescription { ViewDimension = VideoProcessorOutputViewDimension.Texture2D })); }
            encoder = Keep(new Encoder(device, Width, Height, avc));
        }
        catch { Dispose(); throw; }
        T Keep<T>(T x) where T : IDisposable { mine.Add(x); return x; }
        static Texture2DDescription Desc(int w, int h, Format f, BindFlags b) => new() { Width = (uint)w, Height = (uint)h, MipLevels = 1, ArraySize = 1, Format = f, SampleDescription = new(1, 0), Usage = ResourceUsage.Default, BindFlags = b };
    }

    public bool Grab(int ms)
    {
        var r = dup.AcquireNextFrame((uint)ms, out var info, out var res);
        if (r == Vortice.DXGI.ResultCode.WaitTimeout) return false;
        if (r.Failure) throw new LostException("changed: " + r);
        try
        {
            using (res)
            {
                if (info.LastPresentTime == 0 && at >= 0) return false;          // only the pointer moved, and the device draws that itself
                using var t = res.QueryInterface<ID3D11Texture2D>(); context.CopyResource(copy, t);
            }
        }
        finally { dup.ReleaseFrame(); }
        at = (at + 1) % Pool;
        vc.VideoProcessorBlt(converter, nvView[at], 0, 1, [new VideoProcessorStream { Enable = true, InputSurface = copyView }]).CheckError();
        return true;
    }
    public void Encode(uint number, bool whole) => encoder.Put(number, nv[at], whole);
    public bool Take(out uint number, out byte[] annexB) => encoder.Take(out number, out annexB);
    public void Rate(int bits) => encoder.Rate(bits);
    public void Dispose() { for (var i = mine.Count - 1; i >= 0; i--) try { mine[i].Dispose(); } catch (Exception e) { Log.Note("closing: " + e.Message); } mine.Clear(); }
}

/// <summary>The graphics chip's HEVC compressor, through Windows' Media Foundation.</summary>
sealed unsafe class Encoder : IDisposable
{
    // Settings from Windows' codecapi.h
    static readonly Guid LowLatency = new("9c27891a-ed7a-40e1-88e8-b22727a024ee"), RateMode = new("1c0608e9-370c-4710-8a58-cb6181c42423"), MeanRate = new("f7222374-2144-4815-b550-a37f8e12ee52"),
        Gop = new("95f31b26-95a4-41aa-9303-246a7fc6eef1"), ForceKey = new("398c1b98-8353-475a-9ef2-8f265d260345"), BPictures = new("8d390aac-dc5c-4200-b57f-814d04babab2"), Speed = new("98332df8-03cd-476b-89fa-3f9e442dec9f");
    static readonly Guid CodecApi = new("901db4c7-31ce-41a2-85dc-8fa0bf41b8da"), Generator = new("2cd0bd52-bcd5-4b89-b62c-eadc0c031e7d");
    static readonly Lock starting = new(); static bool started;

    readonly IMFTransform mft; readonly IMFActivate source; readonly IMFDXGIDeviceManager? manager; readonly IntPtr events, settings; readonly bool async, avc; bool provides; readonly Queue<uint> numbers = []; readonly Queue<(uint, byte[])> done = []; int wants, ready; byte[] header = [];
    public string Name { get; }

    public Encoder(ID3D11Device device, int w, int h, bool avc = false)
    {
        this.avc = avc;
        lock (starting) if (!started) { MediaFactory.MFStartup().CheckError(); started = true; }
        var subtype = avc ? VideoFormatGuids.H264 : VideoFormatGuids.Hevc;
        RegisterTypeInfo from = new() { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = VideoFormatGuids.NV12 }, to = new() { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = subtype };
        var trouble = "none found";
        // The graphics chip first, then a compressor that runs on the processor, if this PC has one.
        foreach (var flags in new[] { EnumFlag.EnumFlagHardware | EnumFlag.EnumFlagSortandfilter, EnumFlag.EnumFlagSyncmft | EnumFlag.EnumFlagSortandfilter })
            foreach (var a in MediaFactory.MFTEnumEx(TransformCategoryGuids.VideoEncoder, (uint)flags, from, to))
            {
                var name = "encoder"; IMFTransform? m = null; IMFDXGIDeviceManager? dm = null; IntPtr ev = 0, set = 0;
                try
                {
                    try { name = a.GetString(TransformAttributeKeys.MftFriendlyNameAttribute); } catch (SharpGenException) { }
                    m = a.ActivateObject<IMFTransform>(); var isAsync = false;
                    try { using var at = m.Attributes; isAsync = at.GetUInt32(TransformAttributeKeys.TransformAsync, out var v).Success && v != 0; if (isAsync) at.Set(TransformAttributeKeys.TransformAsyncUnlock, 1u).CheckError(); at.Set(LowLatency, 1u); } catch (SharpGenException) when (!isAsync) { }
                    if (isAsync) { dm = MediaFactory.MFCreateDXGIDeviceManager(); dm.ResetDevice(device).CheckError(); m.ProcessMessage(TMessageType.MessageSetD3DManager, (UIntPtr)(nuint)(nint)dm.NativePointer); ev = Ask(m.NativePointer, Generator); if (ev == 0) throw new NotSupportedException("no events"); }
                    set = Ask(m.NativePointer, CodecApi);
                    Tell(set, LowLatency, true); Tell(set, RateMode, 0u); Tell(set, MeanRate, 24_000_000u); Tell(set, BPictures, 0u); Tell(set, Gop, 100_000u); Tell(set, Speed, 100u);
                    using (var t = Type(subtype, w, h)) { t.Set(MediaTypeAttributeKeys.AvgBitrate, 24_000_000u); t.Set(MediaTypeAttributeKeys.Mpeg2Profile, avc ? 77u : 1u); m.SetOutputType(0, t, 0); }
                    using (var t = Type(VideoFormatGuids.NV12, w, h)) m.SetInputType(0, t, 0);
                    provides = (m.GetOutputStreamInfo(0).Flags & 0x300) != 0;
                    m.ProcessMessage(TMessageType.MessageNotifyBeginStreaming, 0); m.ProcessMessage(TMessageType.MessageNotifyStartOfStream, 0);
                    mft = m; source = a; manager = dm; async = isAsync; events = ev; settings = set; Name = name; ReadHeader(); Log.Note($"compressor: {name}{(isAsync ? "" : ", on the processor")}"); return;
                }
                catch (Exception e) when (e is SharpGenException or NotSupportedException or COMException) { trouble = $"{name}: {e.Message}"; Log.Note("compressor refused, " + trouble); if (ev != 0) Marshal.Release(ev); if (set != 0) Marshal.Release(set); dm?.Dispose(); m?.Dispose(); a.Dispose(); }
            }
        throw new NotSupportedException($"This PC's graphics chip can't make the kind of video Magic Screen needs ({(avc ? "H.264" : "HEVC")}). Updating the graphics driver may help. ({trouble})");
    }
    static IMFMediaType Type(Guid sub, int w, int h)
    {
        var t = MediaFactory.MFCreateMediaType(); t.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video); t.Set(MediaTypeAttributeKeys.Subtype, sub);
        t.Set(MediaTypeAttributeKeys.FrameSize, (ulong)w << 32 | (uint)h); t.Set(MediaTypeAttributeKeys.FrameRate, 60ul << 32 | 1); t.Set(MediaTypeAttributeKeys.PixelAspectRatio, 1ul << 32 | 1); t.Set(MediaTypeAttributeKeys.InterlaceMode, 2u);
        t.Set(MediaTypeAttributeKeys.VideoPrimaries, 2u); t.Set(MediaTypeAttributeKeys.YuvMatrix, 1u); t.Set(MediaTypeAttributeKeys.TransferFunction, 5u); t.Set(MediaTypeAttributeKeys.VideoNominalRange, 2u); return t;
    }
    void ReadHeader() { try { using var t = mft.GetOutputCurrentType(0); header = t.GetBlob(MediaTypeAttributeKeys.MpegSequenceHeader) ?? []; } catch (SharpGenException) { } }
    static IntPtr Ask(IntPtr p, Guid id) => Marshal.QueryInterface(p, in id, out var r) >= 0 ? r : 0;

    /// <summary>ICodecAPI.SetValue, the tenth entry in its table. Compressors differ in what they accept, so a refusal is fine.</summary>
    static bool Tell(IntPtr api, Guid what, object value)
    {
        if (api == 0) return false;
        var v = stackalloc byte[24]; new Span<byte>(v, 24).Clear();
        if (value is bool b) { *(ushort*)v = 11; *(short*)(v + 8) = (short)(b ? -1 : 0); } else { *(ushort*)v = 19; *(uint*)(v + 8) = (uint)value; }
        return ((delegate* unmanaged[Stdcall]<IntPtr, Guid*, byte*, int>)(*(IntPtr**)api)[9])(api, &what, v) >= 0;
    }
    public void Rate(int bits) => Tell(settings, MeanRate, (uint)bits);

    /// <summary>Collects what the compressor has to say, without waiting.</summary>
    void Hear()
    {
        if (!async) return;
        while (true)
        {
            // IMFMediaEventGenerator.GetEvent is the fourth entry; 1 means don't wait.
            IntPtr e; if (((delegate* unmanaged[Stdcall]<IntPtr, int, IntPtr*, int>)(*(IntPtr**)events)[3])(events, 1, &e) < 0) break;
            using var ev = new IMFMediaEvent(e); if (ev.EventType == MediaEventTypes.TransformNeedInput) wants++; else if (ev.EventType == MediaEventTypes.TransformHaveOutput) ready++;
        }
        while (ready > 0) { ready--; Collect(); }
    }
    public void Put(uint number, ID3D11Texture2D picture, bool whole)
    {
        if (async) { var until = Environment.TickCount64 + 500; for (Hear(); wants == 0; Hear()) { if (Environment.TickCount64 > until) throw new LostException("the compressor is stuck"); Thread.Sleep(1); } wants--; }
        if (whole) Tell(settings, ForceKey, 1u);
        using var buffer = MediaFactory.MFCreateDXGISurfaceBuffer(typeof(ID3D11Texture2D).GUID, picture, 0, false); buffer.CurrentLength = buffer.MaxLength;
        using var s = MediaFactory.MFCreateSample(); s.AddBuffer(buffer); s.SampleTime = number * 166_667L; s.SampleDuration = 166_667;
        mft.ProcessInput(0, s, 0); numbers.Enqueue(number);
        if (!async) while (Collect()) { }
    }
    bool Collect()
    {
        IMFSample? room = null; IMFMediaBuffer? space = null;
        try
        {
            if (!provides) { room = MediaFactory.MFCreateSample(); space = MediaFactory.MFCreateMemoryBuffer(Math.Max(mft.GetOutputStreamInfo(0).Size, 4_000_000)); room.AddBuffer(space); }
            var o = new OutputDataBuffer { StreamID = 0, Sample = room! }; var r = mft.ProcessOutput(ProcessOutputFlags.None, 1, ref o, out _); o.Events?.Dispose();
            if (r == Vortice.MediaFoundation.ResultCode.TransformNeedMoreInput) return false;
            if (r == Vortice.MediaFoundation.ResultCode.TransformStreamChange) { using (var t = mft.GetOutputAvailableType(0, 0)) mft.SetOutputType(0, t, 0); ReadHeader(); return true; }
            r.CheckError(); if (o.Sample == null) return false;
            byte[] d; using (var all = o.Sample.ConvertToContiguousBuffer()) { all.Lock(out var p, out _, out var n); d = new Span<byte>((void*)p, n).ToArray(); all.Unlock(); }
            if (o.Sample != room) o.Sample.Dispose();
            var kinds = Frame.Parts(d).Select(x => avc ? d[x.Start] & 31 : d[x.Start] >> 1 & 63).ToList();
            // Some compressors tell the decoder's settings only once, on the side.
            if ((avc ? kinds.Contains(5) : kinds.Any(k => k is >= 16 and <= 21)) && !kinds.Contains(avc ? 7 : 33)) { if (header.Length == 0) ReadHeader(); d = [.. header, .. d]; }
            if (numbers.TryDequeue(out var number)) done.Enqueue((number, d));
            return true;
        }
        finally { space?.Dispose(); room?.Dispose(); }
    }
    public bool Take(out uint number, out byte[] annexB) { Hear(); if (done.TryDequeue(out var x)) { (number, annexB) = x; return true; } number = 0; annexB = []; return false; }
    public void Dispose()
    {
        try { mft.ProcessMessage(TMessageType.MessageNotifyEndOfStream, 0); mft.ProcessMessage(TMessageType.MessageCommandFlush, 0); mft.ProcessMessage(TMessageType.MessageNotifyEndStreaming, 0); } catch (SharpGenException) { }
        if (events != 0) Marshal.Release(events); if (settings != 0) Marshal.Release(settings); mft.Dispose(); try { source.ShutdownObject(); } catch (SharpGenException) { } source.Dispose(); manager?.Dispose();
    }
}
