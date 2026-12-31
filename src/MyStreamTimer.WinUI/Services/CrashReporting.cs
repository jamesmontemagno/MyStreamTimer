using System.Reflection;
using System.Runtime.InteropServices;
using Sentry;
using Sentry.Protocol;

namespace MyStreamTimer.WinUI.Services;

/// <summary>
/// Sends crash and unhandled-error reports to Sentry unless the user turns them off in Settings.
/// No tracing, sessions, screenshots or personal data are collected.
/// </summary>
public static class CrashReporting
{
    internal enum StartupPhase { None, Initialization, SettingsLoad, TimerAutostart, WindowSetup }

    // A DSN only identifies where to send reports; it is safe to ship in a client app.
    const string DefaultDsn = "https://b5e57ecc6148288a568362520b3eebaa@o4512545015726080.ingest.us.sentry.io/4512697040044032";

    static volatile bool enabled;
    static int initialized;
    internal static volatile StartupPhase Phase = StartupPhase.None;

#if DEBUG
    const string ReportEnvironment = "development";
#else
    const string ReportEnvironment = "production";
#endif
    static readonly Assembly AppAssembly = typeof(CrashReporting).Assembly;
    static readonly string ReportRelease = $"MyStreamTimer@{AppAssembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? AppAssembly.GetName().Version?.ToString()}";

    public static bool IsEnabled => enabled;

    /// <summary>Starts the SDK the first time reports are enabled; turning reports off drops every later event.</summary>
    public static void SetEnabled(bool enable)
    {
        enabled = enable;
        if (!enable || Interlocked.Exchange(ref initialized, 1) == 1)
            return;

        try
        {
            SentrySdk.Init(options =>
            {
                options.Dsn = Environment.GetEnvironmentVariable("SENTRY_DSN") is { Length: > 0 } dsn
                    ? dsn
                    : AppAssembly.GetCustomAttributes<AssemblyMetadataAttribute>()
                        .FirstOrDefault(attribute => attribute.Key == "SentryDsn")?.Value ?? DefaultDsn;
                options.Release = ReportRelease;
                options.Environment = ReportEnvironment;
                options.IsGlobalModeEnabled = true;
                options.SendDefaultPii = false;
                options.AutoSessionTracking = false;
                options.SendClientReports = false;
                options.MaxBreadcrumbs = 0;
                options.SetBeforeSend((sentryEvent, _) => enabled ? Sanitize(sentryEvent, Phase) : null);
            });
            AppDiagnostics.Record("crash-reporting-started");
        }
        catch (Exception ex)
        {
            AppDiagnostics.Record("crash-reporting-failed", exception: ex);
        }
    }

    public static void Capture(Exception exception)
    {
        if (!enabled || !SentrySdk.IsEnabled)
            return;

        SentrySdk.CaptureException(exception);
        SentrySdk.Flush(TimeSpan.FromSeconds(2));
    }

    internal static SentryEvent Sanitize(SentryEvent source, StartupPhase phase)
    {
        var exceptions = (source.SentryExceptions ?? []).ToArray();
        var threads = (source.SentryThreads ?? []).ToArray();
        var report = new SentryEvent
        {
            Level = source.Level,
            Environment = ReportEnvironment,
            Release = ReportRelease,
            SentryExceptions = exceptions.Select(error => new SentryException
            {
                Type = AllowedExceptionType(error.Type),
                ThreadId = error.ThreadId,
                Stacktrace = SafeStack(error.Stacktrace),
                Mechanism = error.Mechanism is not { } mechanism ? null : new Mechanism
                {
                    Handled = mechanism.Handled,
                    Synthetic = mechanism.Synthetic,
                    IsExceptionGroup = mechanism.IsExceptionGroup,
                    ExceptionId = mechanism.ExceptionId,
                    ParentId = mechanism.ParentId,
                },
            }).ToArray(),
            SentryThreads = threads.Select(thread => new SentryThread
            {
                Id = thread.Id,
                Crashed = thread.Crashed,
                Current = thread.Current,
                Main = thread.Main,
                Stacktrace = SafeStack(thread.Stacktrace),
            }).ToArray(),
            // Keep image indices and debug IDs so Sentry can match managed frames to the uploaded PDBs.
            DebugImages = source.DebugImages?.Select(image => new DebugImage
            {
                Type = image.Type,
                DebugId = image.DebugId,
                DebugChecksum = image.DebugChecksum,
                CodeId = image.CodeId,
                ImageAddress = image.ImageAddress,
                ImageSize = image.ImageSize,
                CodeFile = KnownBinaryName(image.CodeFile),
                DebugFile = KnownBinaryName(image.DebugFile),
            }).ToList(),
        };
        report.Sdk.Name = "sentry.dotnet";
        report.Sdk.Version = typeof(SentrySdk).Assembly.GetName().Version?.ToString();
        report.Contexts.OperatingSystem.Name = "Windows";
        report.Contexts.OperatingSystem.Version = Environment.OSVersion.Version.ToString();
        report.Contexts.Device.Architecture = RuntimeInformation.ProcessArchitecture.ToString();

        var startupPhase = phase switch
        {
            StartupPhase.Initialization => "initialization",
            StartupPhase.SettingsLoad => "settings_load",
            StartupPhase.TimerAutostart => "timer_autostart",
            StartupPhase.WindowSetup => "window_setup",
            _ => null,
        };
        var timerOutput = exceptions.Select(error => error.Stacktrace)
            .Concat(threads.Where(thread => thread.Crashed == true || thread.Current == true).Select(thread => thread.Stacktrace))
            .Any(stack => stack?.Frames.Any(IsTimerOutputFrame) == true);
        report.SetTag("component", timerOutput ? "timer_output" : startupPhase is null ? "runtime" : "startup");
        if (startupPhase is not null)
            report.SetTag("startup_phase", startupPhase);
        if (AllowedErrorCode(source.Exception?.HResult) is { } code)
            report.SetTag("error_code", code);
        return report;
    }

    static bool IsTimerOutputFrame(SentryStackFrame frame) =>
        frame.Module == "MyStreamTimer.Core.Services.FileOutputService" ||
        (KnownBinaryName(frame.Package) is "MyStreamTimer.Core" or "MyStreamTimer.Core.dll" &&
         frame.Function?.Contains("FileOutputService.", StringComparison.Ordinal) == true);

    static SentryStackTrace? SafeStack(SentryStackTrace? stack) => stack is null ? null : new SentryStackTrace
    {
        AddressAdjustment = stack.AddressAdjustment,
        Frames = stack.Frames.Select(frame =>
        {
            // These symbols come from compiled app/framework methods, not exception text or file paths.
            var knownBinary = KnownBinaryName(frame.Package);
            var keepSymbol = knownBinary is not null || IsFrameworkSymbol(frame.Package) ||
                IsFrameworkSymbol(frame.Module) || frame.Module?.StartsWith("MyStreamTimer.", StringComparison.Ordinal) == true;
            return new SentryStackFrame
            {
                Module = keepSymbol ? frame.Module : null,
                Function = keepSymbol ? frame.Function : null,
                Package = knownBinary,
                InApp = frame.InApp,
                LineNumber = frame.LineNumber,
                ColumnNumber = frame.ColumnNumber,
                ImageAddress = frame.ImageAddress,
                SymbolAddress = frame.SymbolAddress,
                InstructionAddress = frame.InstructionAddress,
                AddressMode = frame.AddressMode,
                FunctionId = frame.FunctionId,
            };
        }).ToArray(),
    };

    static bool IsFrameworkSymbol(string? value) => value is not null &&
        (value.StartsWith("System.", StringComparison.Ordinal) ||
         value.StartsWith("Microsoft.", StringComparison.Ordinal) ||
         value.StartsWith("WinRT.", StringComparison.Ordinal));

    static string? KnownBinaryName(string? path)
    {
        if (path is null)
            return null;
        var name = path[(Math.Max(path.LastIndexOf('/'), path.LastIndexOf('\\')) + 1)..].Split(',', 2)[0];
        return name switch
        {
            "MyStreamTimer" or "MyStreamTimer.Core" or "MyStreamTimer.dll" or "MyStreamTimer.Core.dll" or
            "MyStreamTimer.exe" or "MyStreamTimer.pdb" or "MyStreamTimer.Core.pdb" => name,
            _ => null,
        };
    }

    static string AllowedExceptionType(string? type) => type switch
    {
        "System.ArgumentException" or "System.ArgumentNullException" or "System.ArgumentOutOfRangeException" or
        "System.InvalidOperationException" or "System.NullReferenceException" or "System.OutOfMemoryException" or
        "System.IndexOutOfRangeException" or "System.OverflowException" or "System.TimeoutException" or
        "System.IO.IOException" or "System.IO.FileNotFoundException" or "System.IO.DirectoryNotFoundException" or
        "System.UnauthorizedAccessException" or "System.Runtime.InteropServices.COMException" or
        "System.AggregateException" or "System.TypeInitializationException" or "Microsoft.UI.Xaml.Markup.XamlParseException" => type,
        _ => "UnknownException",
    };

    static string? AllowedErrorCode(int? hresult) => hresult switch
    {
        unchecked((int)0x80070005) => "access_denied",
        unchecked((int)0x80070002) => "file_not_found",
        unchecked((int)0x80070003) => "path_not_found",
        unchecked((int)0x80070020) => "sharing_violation",
        unchecked((int)0x80070070) => "disk_full",
        unchecked((int)0x8007000E) => "out_of_memory",
        _ => null,
    };
}
