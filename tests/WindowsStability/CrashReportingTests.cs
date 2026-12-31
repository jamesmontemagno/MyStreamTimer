using System.Text;
using System.Text.Json;
using MyStreamTimer.Core.Services;
using MyStreamTimer.WinUI.Services;
using Sentry;
using Sentry.Extensibility;
using Sentry.Protocol;

namespace MyStreamTimer.Core.Tests.Diagnostics;

public sealed class CrashReportingTests
{
    private const string Private = "Could not connect to 192.0.2.10. Contact private-user@example.invalid.";

    [Fact]
    public void Sends_only_the_allowlisted_error_details_and_diagnostic_labels()
    {
        var source = new SentryEvent(new UnauthorizedAccessException(Private))
        {
            Release = Private,
            ServerName = Private,
            Message = new SentryMessage { Formatted = Private },
        };
        source.Request.Url = $"https://example.invalid/?value={Private}";
        source.User.Email = Private;
        source.Contexts["custom"] = new Dictionary<string, object> { ["value"] = Private };
        source.SetExtra("detail", Private);
        source.SetTag("component", Private);
        var mechanism = new Mechanism { Description = Private, Handled = false };
        mechanism.Data["arbitrary"] = Private;
        var frame = new SentryStackFrame
        {
            Module = "MyStreamTimer.Core.Services.FileOutputService",
            Function = "Write",
            FileName = Private,
            AbsolutePath = Private,
            Package = $@"C:\{Private}\MyStreamTimer.Core.dll",
            ContextLine = Private,
            AddressMode = "rel:0",
            InstructionAddress = 32,
        };
        frame.Vars["value"] = Private;
        source.SentryExceptions =
        [
            new() { Type = "System.UnauthorizedAccessException", Value = Private, Mechanism = mechanism,
                Stacktrace = new SentryStackTrace { Frames = [frame] } },
            new() { Type = Private, Value = Private },
        ];
        source.SentryThreads = [new SentryThread { Name = Private }];
        source.DebugImages =
        [
            new() { Type = "pe_dotnet", DebugId = "c45a2e8d-abbf-4e07-87b6-864f2bdbc6d1-1",
                DebugFile = $@"C:\{Private}\MyStreamTimer.Core.pdb" },
        ];

        var report = CrashReporting.Sanitize(source, CrashReporting.StartupPhase.TimerAutostart);
        var errors = report.SentryExceptions!.ToArray();
        Assert.Equal("System.UnauthorizedAccessException", errors[0].Type);
        Assert.Equal("UnknownException", errors[1].Type);
        Assert.False(errors[0].Mechanism!.Handled);
        Assert.Equal("rel:0", errors[0].Stacktrace!.Frames[0].AddressMode);
        Assert.Equal(source.DebugImages[0].DebugId, report.DebugImages![0].DebugId);
        Assert.Equal("MyStreamTimer.Core.pdb", report.DebugImages[0].DebugFile);
        Assert.Equal("timer_output", report.Tags["component"]);
        Assert.Equal("timer_autostart", report.Tags["startup_phase"]);
        Assert.Equal("access_denied", report.Tags["error_code"]);

        using var buffer = new MemoryStream();
        using (var writer = new Utf8JsonWriter(buffer))
            report.WriteTo(writer, null);
        var json = Encoding.UTF8.GetString(buffer.ToArray());
        Assert.DoesNotContain("private-user", json);
        Assert.DoesNotContain("192.0.2.10", json);
        Assert.DoesNotContain("\"request\"", json);
        Assert.DoesNotContain("\"extra\"", json);
    }

    [Fact]
    public void Ignores_unrecognized_error_codes_and_uses_no_startup_label_at_runtime()
    {
        var source = new SentryEvent(new System.Runtime.InteropServices.COMException(Private, 1234567));
        source.SetTag("startup_phase", "settings_load");
        var report = CrashReporting.Sanitize(source, CrashReporting.StartupPhase.None);

        Assert.Equal("runtime", report.Tags["component"]);
        Assert.False(report.Tags.ContainsKey("startup_phase"));
        Assert.False(report.Tags.ContainsKey("error_code"));
    }

    [Fact]
    public void Recognizes_timer_output_in_sdk_generated_managed_stack_frames()
    {
        var error = Assert.Throws<ArgumentException>(() => new FileOutputService().PrepareTarget("\0", "timer.txt"));
        var source = new SentryEvent(error);
        var factory = new SentryStackTraceFactory(new SentryOptions { StackTraceMode = StackTraceMode.Enhanced });
        source.SentryExceptions = [new SentryException { Stacktrace = factory.Create(error) }];

        var report = CrashReporting.Sanitize(source, CrashReporting.StartupPhase.None);

        Assert.Equal("timer_output", report.Tags["component"]);
        Assert.Contains(report.SentryExceptions!.Single().Stacktrace!.Frames,
            frame => frame.Function?.Contains("FileOutputService.PrepareTarget", StringComparison.Ordinal) == true);
    }
}
