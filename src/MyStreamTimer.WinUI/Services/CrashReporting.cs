using System.Reflection;
using MyStreamTimer.Core.Diagnostics;
using Sentry;

namespace MyStreamTimer.WinUI.Services;

/// <summary>
/// Sends crash and unhandled-error reports to Sentry unless the user turns them off in Settings.
/// No tracing, sessions, screenshots or personal data are collected.
/// </summary>
public static class CrashReporting
{
    // A DSN only identifies where to send reports; it is safe to ship in a client app.
    const string DefaultDsn = "https://b5e57ecc6148288a568362520b3eebaa@o4512545015726080.ingest.us.sentry.io/4512697040044032";

    static volatile bool enabled;
    static int initialized;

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
                    : typeof(CrashReporting).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
                        .FirstOrDefault(attribute => attribute.Key == "SentryDsn")?.Value ?? DefaultDsn;
#if DEBUG
                options.Environment = "development";
#else
                options.Environment = "production";
#endif
                options.IsGlobalModeEnabled = true;
                options.SendDefaultPii = false;
                options.AutoSessionTracking = false;
                options.MaxBreadcrumbs = 0;
                options.SetBeforeSend(Scrub);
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

    static SentryEvent? Scrub(SentryEvent sentryEvent, SentryHint hint)
    {
        if (!enabled)
            return null;

        var profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        sentryEvent.ServerName = null;
        sentryEvent.User = new SentryUser();
        sentryEvent.Contexts.Device.Timezone = null;
        sentryEvent.Contexts.Device.BootTime = null;
        foreach (var key in sentryEvent.Contexts.Keys.Where(k => k.Contains("Culture", StringComparison.OrdinalIgnoreCase)).ToList())
            sentryEvent.Contexts.Remove(key);
        if (sentryEvent.Message is { } message)
        {
            message.Message = CrashReportPrivacy.Redact(message.Message, profile);
            message.Formatted = CrashReportPrivacy.Redact(message.Formatted, profile);
        }
        foreach (var exception in sentryEvent.SentryExceptions ?? [])
        {
            exception.Value = CrashReportPrivacy.Redact(exception.Value, profile);
            // Exception.Data entries are free-form, so scrub every string value too.
            if (exception.Mechanism?.Data is { } data)
            {
                foreach (var (key, value) in data.ToList())
                {
                    if (value is string text)
                        data[key] = CrashReportPrivacy.Redact(text, profile)!;
                }
            }
        }
        return sentryEvent;
    }
}
