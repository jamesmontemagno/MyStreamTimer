using MyStreamTimer.Core.Diagnostics;

namespace MyStreamTimer.Core.Tests.Diagnostics;

public sealed class CrashReportPrivacyTests
{
    [Theory]
    [InlineData(@"Could not write C:\Users\Jane\Videos\timer.txt", @"Could not write %USERPROFILE%\Videos\timer.txt")]
    [InlineData(@"Could not write c:\users\jane\Videos\timer.txt", @"Could not write %USERPROFILE%\Videos\timer.txt")]
    [InlineData("Could not write C:/Users/Jane/Videos/timer.txt", "Could not write %USERPROFILE%/Videos/timer.txt")]
    [InlineData(@"Could not write D:\Stream\timer.txt", @"Could not write D:\Stream\timer.txt")]
    public void Removes_the_user_profile_folder(string message, string expected)
    {
        Assert.Equal(expected, CrashReportPrivacy.RedactUserProfile(message, @"C:\Users\Jane\"));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    public void Leaves_text_unchanged_without_a_profile(string? profile)
    {
        Assert.Equal(@"C:\Users\Jane\timer.txt", CrashReportPrivacy.RedactUserProfile(@"C:\Users\Jane\timer.txt", profile));
    }

    [Theory]
    [InlineData("Connection to 192.168.1.20 failed", "Connection to [ip] failed")]
    [InlineData("Connection to 192.168.1.20:4455 failed", "Connection to [ip]:4455 failed")]
    [InlineData("Connection to fe80::1%12 failed", "Connection to [ip] failed")]
    [InlineData("Connection to 2001:db8:0:0:0:0:0:1 failed", "Connection to [ip] failed")]
    [InlineData("Timer at 10:30 on build 10.0.26100.1", "Timer at 10:30 on build 10.0.26100.1")]
    public void Removes_ip_addresses(string message, string expected)
    {
        Assert.Equal(expected, CrashReportPrivacy.RedactIpAddresses(message));
    }

    [Fact]
    public void Redact_removes_profile_and_ip_addresses()
    {
        Assert.Equal(@"%USERPROFILE%\timer.txt from [ip]",
            CrashReportPrivacy.Redact(@"C:\Users\Jane\timer.txt from 10.0.0.5", @"C:\Users\Jane"));
    }
}
