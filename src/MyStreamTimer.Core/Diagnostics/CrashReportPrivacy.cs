using System.Text.RegularExpressions;

namespace MyStreamTimer.Core.Diagnostics;

/// <summary>Removes personal details from text sent with crash reports.</summary>
public static partial class CrashReportPrivacy
{
    public const string RedactedProfile = "%USERPROFILE%";
    public const string RedactedIpAddress = "[ip]";

    /// <summary>Removes the signed-in user's profile folder and any IPv4 or IPv6 addresses.</summary>
    public static string? Redact(string? text, string? userProfilePath) =>
        RedactIpAddresses(RedactUserProfile(text, userProfilePath));

    public static string? RedactUserProfile(string? text, string? userProfilePath)
    {
        if (string.IsNullOrEmpty(text) || string.IsNullOrWhiteSpace(userProfilePath))
            return text;

        var profile = userProfilePath.TrimEnd('\\', '/');
        if (profile.Length == 0)
            return text;

        var redacted = text.Replace(profile, RedactedProfile, StringComparison.OrdinalIgnoreCase);
        var alternate = profile.Replace('\\', '/');
        return alternate == profile ? redacted : redacted.Replace(alternate, RedactedProfile, StringComparison.OrdinalIgnoreCase);
    }

    public static string? RedactIpAddresses(string? text)
    {
        if (string.IsNullOrEmpty(text))
            return text;

        return IPv6().Replace(IPv4().Replace(text, RedactedIpAddress), RedactedIpAddress);
    }

    [GeneratedRegex(@"(?<![\w.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\w.])")]
    private static partial Regex IPv4();

    // Needs at least two colon-separated hex groups plus a "::" or 8 groups, so times like 10:30 are kept.
    [GeneratedRegex(@"(?<![\w:])(?:(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}|(?:[0-9A-Fa-f]{1,4}:){1,7}:(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*)?|::(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*))(?:%\w+)?(?![\w:])")]
    private static partial Regex IPv6();
}
