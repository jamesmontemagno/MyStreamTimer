using MyStreamTimer.Core.Automation;
using MyStreamTimer.Core.Purchases;
using MyStreamTimer.Core.Services;
using MyStreamTimer.Core.Settings;
using MyStreamTimer.Core.Timers;

namespace MyStreamTimer.Core.Tests.Timers;

sealed class FakeClock : IClock
{
    public DateTime Now { get; set; } = new(2026, 1, 1, 12, 0, 0);
    public DateTime UtcNow => Now.ToUniversalTime();
    public void Advance(TimeSpan by) => Now += by;
}

sealed class FakeFiles : IFileOutputService
{
    public readonly List<string> Writes = [];
    public string? LastPath;
    public bool FailWrites;
    public bool FailPrepare;
    public Action? OnPrepareTarget;
    public Action<string>? OnWrite;
    public void EnsureFile(string directory, string fileName) { }
    public string PrepareTarget(string directory, string fileName)
    {
        OnPrepareTarget?.Invoke();
        if (FailPrepare) throw new UnauthorizedAccessException("denied");
        return LastPath = Path.Combine(directory, fileName);
    }
    public void Write(string fullPath, string text)
    {
        OnWrite?.Invoke(text);
        if (FailWrites) throw new IOException("denied");
        lock (Writes) Writes.Add(text);
    }
    public string Last { get { lock (Writes) return Writes.Count == 0 ? "" : Writes[^1]; } }
}

sealed class FakePlatform : ITimerPlatform
{
    public int Beeps;
    public int BeepDelayMs;
    public readonly List<EndSoundSelection> Sounds = [];
    readonly HashSet<string> active = [];
    public void StartActivity(string id) { lock (active) active.Add(id); }
    public void StopActivity(string id) { lock (active) active.Remove(id); }
    public bool HasRunningTimers { get { lock (active) return active.Count > 0; } }
    public async Task BeepAsync(EndSoundSelection sound) { lock (Sounds) Sounds.Add(sound); Interlocked.Increment(ref Beeps); if (BeepDelayMs > 0) await Task.Delay(BeepDelayMs); }
}

public class TimerEngineTests
{
    static (TimerEngine engine, FakeClock clock, FakeFiles files, FakePlatform platform, TimerSettings settings) Create(TimerKind kind, Action<TimerSettings>? configure = null)
    {
        var store = new InMemorySettingsStore();
        var global = new GlobalSettings(store, @"C:\out");
        var settings = new TimerSettings(store, kind);
        configure?.Invoke(settings);
        var clock = new FakeClock();
        var files = new FakeFiles();
        var platform = new FakePlatform();
        // CI runs tests in Release where DEBUG-forced Pro is off; grant Pro so Pro styles/kinds behave as configured.
        global.IsGold = true;
        var engine = new TimerEngine(settings, global, new ProEntitlement(global), files, platform, clock);
        return (engine, clock, files, platform, settings);
    }

    static async Task WaitFor(Func<bool> cond, int ms = 10000)
    {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        while (!cond() && sw.ElapsedMilliseconds < ms)
            await Task.Delay(20);
        Assert.True(cond(), "condition not met in time");
    }

    [Fact]
    public async Task Countdown_writes_text_then_finish_and_beeps()
    {
        var (e, clock, files, platform, _) = Create(TimerKind.Countdown, s => { s.Minutes = 0; s.Seconds = 3; s.MakeSound = true; s.Finish = "Finished"; });
        e.StartStop();
        Assert.Equal(TimerState.Running, e.State);
        await WaitFor(() => files.Last == "Starting in 00:00:03");
        Assert.Equal(@"C:\out\countdown.txt", files.LastPath);

        clock.Advance(TimeSpan.FromSeconds(1));
        await WaitFor(() => files.Last == "Starting in 00:00:02");

        var completed = false;
        e.Completed += (_, _) => completed = true;
        clock.Advance(TimeSpan.FromSeconds(5));
        await WaitFor(() => completed);
        Assert.Equal("Finished", files.Last);
        Assert.Equal("Finished", e.CountdownOutput);
        Assert.Equal(TimerState.Idle, e.State);
        await WaitFor(() => platform.Beeps == 1);
        Assert.False(platform.HasRunningTimers);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task End_sound_obeys_the_timer_switch_and_plays_only_once(bool makeSound)
    {
        var (engine, clock, files, platform, _) = Create(TimerKind.Countdown,
            settings => { settings.Minutes = 0; settings.Seconds = 1; settings.MakeSound = makeSound; settings.Finish = "Finished"; });
        using (engine)
        {
            engine.StartStop();
            await WaitFor(() => files.Last == "Starting in 00:00:01");
            clock.Advance(TimeSpan.FromSeconds(2));
            await WaitFor(() => files.Last == "Finished" && engine.State == TimerState.Idle);
            if (makeSound)
                await WaitFor(() => platform.Beeps == 1);

            clock.Advance(TimeSpan.FromMinutes(1));
            await Task.Delay(300);
            Assert.Equal(makeSound ? 1 : 0, platform.Beeps);
            Assert.Equal("Finished", files.Last);
            Assert.False(platform.HasRunningTimers);
        }
    }

    [Fact]
    public async Task Countdown_plays_its_own_selected_sound()
    {
        var (engine, clock, files, platform, _) = Create(TimerKind.Countdown2,
            s => { s.Minutes = 0; s.Seconds = 1; s.MakeSound = true; s.EndSound = EndSounds.Custom; s.CustomEndSoundPath = @"C:\a.mp3"; });
        using (engine)
        {
            engine.StartStop();
            clock.Advance(TimeSpan.FromSeconds(2));
            await WaitFor(() => platform.Beeps == 1);
            Assert.Equal(new EndSoundSelection(EndSounds.Custom, @"C:\a.mp3"), Assert.Single(platform.Sounds));
        }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Count_up_plays_once_at_target_and_keeps_running(bool makeSound)
    {
        var (engine, clock, files, platform, _) = Create(TimerKind.Countup,
            s => { s.MakeSound = makeSound; s.SoundAtMinutes = 0; s.SoundAtSeconds = 3; s.EndSound = "chime"; });
        using (engine)
        {
            engine.StartStop();
            await WaitFor(() => files.Last == "00:00:00");
            for (var i = 1; i <= 2; i++)
            {
                clock.Advance(TimeSpan.FromSeconds(1));
                await WaitFor(() => files.Last == $"00:00:0{i}");
            }
            Assert.Equal(0, platform.Beeps);

            clock.Advance(TimeSpan.FromSeconds(1));
            await WaitFor(() => files.Last == "00:00:03");
            if (makeSound)
            {
                await WaitFor(() => platform.Beeps == 1);
                Assert.Equal(new EndSoundSelection("chime", ""), Assert.Single(platform.Sounds));
            }

            clock.Advance(TimeSpan.FromSeconds(5));
            await WaitFor(() => files.Last == "00:00:08");
            await Task.Delay(300);
            Assert.Equal(makeSound ? 1 : 0, platform.Beeps);
            Assert.Equal(TimerState.Running, engine.State);
        }
    }

    [Fact]
    public async Task Count_up_URL_start_at_zero_overrides_saved_start_value()
    {
        var (engine, clock, files, _, _) = Create(
            TimerKind.Countup,
            settings =>
            {
                settings.Minutes = 5;
                settings.UseMinutes = true;
            });
        using (engine)
        {
            engine.Apply(UrlCommandParser.Parse("mystreamtimer://countup/?mins=0"));
            await WaitFor(() => files.Last == "00:00:00");

            clock.Advance(TimeSpan.FromSeconds(1));
            await WaitFor(() => files.Last == "00:00:01");
        }
    }

    [Fact]
    public async Task Count_up_sound_does_not_replay_on_resume_but_replays_after_reset()
    {
        var (engine, clock, files, platform, _) = Create(TimerKind.Countup,
            s => { s.MakeSound = true; s.SoundAtMinutes = 0; s.SoundAtSeconds = 2; });
        using (engine)
        {
            engine.StartStop();
            await WaitFor(() => files.Last == "00:00:00");
            clock.Advance(TimeSpan.FromSeconds(3));
            await WaitFor(() => platform.Beeps == 1);

            engine.PauseResume();
            Assert.Equal(TimerState.Paused, engine.State);
            engine.PauseResume();
            clock.Advance(TimeSpan.FromSeconds(2));
            await WaitFor(() => files.Last == "00:00:05");
            await Task.Delay(300);
            Assert.Equal(1, platform.Beeps);

            engine.Reset();
            await WaitFor(() => files.Last == "00:00:00");
            clock.Advance(TimeSpan.FromSeconds(2));
            await WaitFor(() => platform.Beeps == 2);
        }
    }

    [Fact]
    public async Task Count_up_started_past_target_is_silent_until_added_time_crosses_it_once()
    {
        var (engine, clock, files, platform, _) = Create(TimerKind.Countup,
            s => { s.MakeSound = true; s.SoundAtMinutes = 5; s.SoundAtSeconds = 0; });
        using (engine)
        {
            engine.StartAtBoot(10);
            await WaitFor(() => files.Last == "00:10:00");
            clock.Advance(TimeSpan.FromSeconds(2));
            await WaitFor(() => files.Last == "00:10:02");
            await Task.Delay(300);
            Assert.Equal(0, platform.Beeps);

            engine.AddMinutes(-6);
            await WaitFor(() => files.Last == "00:04:02");
            engine.AddMinutes(2);
            await WaitFor(() => platform.Beeps == 1);

            // once per run: dropping back below the target and crossing it again stays silent
            engine.AddMinutes(-3);
            await WaitFor(() => files.Last == "00:03:02");
            engine.AddMinutes(3);
            await WaitFor(() => files.Last == "00:06:02");
            await Task.Delay(300);
            Assert.Equal(1, platform.Beeps);
        }
    }

    [Theory]
    [InlineData(0, 3, 3, true)]
    [InlineData(2, 3, 3, true)]
    [InlineData(2, 10, 3, true)]
    [InlineData(3, 4, 3, false)]
    [InlineData(1, 2, 3, false)]
    [InlineData(0, 5, 0, false)]
    public void Count_up_sound_plays_only_when_crossing_the_target(int previous, int current, int target, bool expected)
    {
        Assert.Equal(expected, TimerEngine.ShouldPlayCountUpSound(
            TimeSpan.FromSeconds(previous), TimeSpan.FromSeconds(current), TimeSpan.FromSeconds(target)));
    }

    [Fact]
    public async Task Start_during_finish_beep_is_not_orphaned()
    {
        var (e, clock, files, platform, _) = Create(TimerKind.Countdown, s => { s.Minutes = 0; s.Seconds = 1; s.MakeSound = true; });
        platform.BeepDelayMs = 500; // slow beep like the real 3x200ms pattern
        e.StartStop();
        var completed = false;
        e.Completed += (_, _) => completed = true;
        clock.Advance(TimeSpan.FromSeconds(5));
        await WaitFor(() => completed);

        // user hits Start while the beep is still playing
        e.Settings.Minutes = 1; e.Settings.Seconds = 0;
        e.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:01:00");
        await Task.Delay(700); // let the old loop finish its beep

        e.StartStop(); // Stop must cancel the new loop
        await WaitFor(() => e.State == TimerState.Idle);
        var count = files.Writes.Count;
        clock.Advance(TimeSpan.FromSeconds(1));
        await Task.Delay(400);
        Assert.Equal(count, files.Writes.Count); // no orphan loop still writing
    }

    [Fact]
    public async Task Clock_time_mode_counts_down_to_finish_time_and_wraps_midnight()
    {
        var (e, clock, files, _, _) = Create(TimerKind.Countdown3, s => { s.UseMinutes = false; s.FinishAtTime = new TimeSpan(12, 30, 0); });
        clock.Now = new DateTime(2026, 1, 1, 12, 0, 0);
        e.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:30:00");
        e.StartStop();

        // finish time already passed today -> wraps to tomorrow
        var (e2, clock2, files2, _, _) = Create(TimerKind.Countdown3, s => { s.UseMinutes = false; s.FinishAtTime = new TimeSpan(1, 0, 0); });
        clock2.Now = new DateTime(2026, 1, 1, 23, 0, 0);
        e2.StartStop();
        await WaitFor(() => files2.Last == "Starting in 02:00:00");
        e2.Dispose();
        Assert.Equal(TimerState.Idle, e.State);
    }

    [Fact]
    public async Task Url_pause_resume_reset_apply_like_legacy_Init()
    {
        var (e, clock, files, _, _) = Create(TimerKind.Countdown, s => { s.Minutes = 1; });
        e.Apply(new UrlCommand(CommandAction.Start, 2, "countdown"));
        await WaitFor(() => files.Last == "Starting in 00:02:00");

        e.Apply(new UrlCommand(CommandAction.Pause, -1, "countdown"));
        Assert.Equal(TimerState.Paused, e.State);
        e.Apply(new UrlCommand(CommandAction.Pause, -1, "countdown")); // idempotent
        Assert.Equal(TimerState.Paused, e.State);

        e.Apply(new UrlCommand(CommandAction.Resume, -1, "countdown"));
        Assert.Equal(TimerState.Running, e.State);
        e.Apply(new UrlCommand(CommandAction.Resume, -1, "countdown")); // idempotent
        Assert.Equal(TimerState.Running, e.State);

        e.Apply(new UrlCommand(CommandAction.Subtract, 1, "countdown"));
        clock.Advance(TimeSpan.FromSeconds(1));
        await WaitFor(() => files.Last == "Starting in 00:00:59");

        e.Apply(new UrlCommand(CommandAction.Reset, -1, "countdown"));
        await WaitFor(() => files.Last == "Starting in 00:01:00"); // reset uses the configured duration, not bootMins
        e.Apply(new UrlCommand(CommandAction.Stop, -1, "countdown"));
        Assert.Equal(TimerState.Idle, e.State);
        e.Apply(new UrlCommand(CommandAction.Stop, -1, "countdown")); // no-op when idle
        Assert.Equal(TimerState.Idle, e.State);
    }

    [Fact]
    public async Task Stop_forces_idle_from_running_and_paused()
    {
        var (e, clock, files, _, _) = Create(TimerKind.Countdown, s => { s.Minutes = 1; });
        e.Stop(); // idle -> no-op
        Assert.Equal(TimerState.Idle, e.State);

        e.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:01:00");
        e.Stop();
        Assert.Equal(TimerState.Idle, e.State);
        Assert.Equal("", files.Last);

        e.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:01:00");
        e.PauseResume();
        Assert.Equal(TimerState.Paused, e.State);
        e.Stop();
        Assert.Equal(TimerState.Idle, e.State);
        Assert.False(e.CanPauseResume);
        Assert.Equal("", files.Last);
        Assert.Equal("", e.CountdownOutput);

        // a following Start uses configured duration, not stale pause data
        e.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:01:00");
        e.StartStop();
    }

    [Fact]
    public async Task Real_clock_countdown_never_skips_a_second()
    {
        // Uses the real clock: every consecutive second must be written (no 5 -> 3 jumps).
        var store = new InMemorySettingsStore();
        var global = new GlobalSettings(store, @"C:\out") { IsGold = true };
        var settings = new TimerSettings(store, TimerKind.Countdown) { Minutes = 0, Seconds = 6, Output = "{0:ss}" };
        var files = new FakeFiles();
        var e = new TimerEngine(settings, global, new ProEntitlement(global), files, new FakePlatform());
        var done = false;
        e.Completed += (_, _) => done = true;
        e.StartStop();
        await WaitFor(() => done, 12000);

        var seconds = files.Writes.Where(w => w.Length > 0 && w != "Let's do this!").Select(int.Parse).ToList();
        Assert.True(seconds.Count >= 5, $"too few samples: {string.Join(',', seconds)}");
        for (var i = 1; i < seconds.Count; i++)
            Assert.True(seconds[i] == seconds[i - 1] - 1, $"skipped a second: {string.Join(',', seconds)}");
        Assert.Equal(0, seconds[^1]);
    }

    [Fact]
    public void Boot_start_and_metadata()
    {
        var (e, _, files, platform, _) = Create(TimerKind.Countup2);
        Assert.True(e.RequiresPro);
        Assert.False(e.IsDown);
        Assert.False(e.IsTime);
        Assert.Same(e.Settings, e.Settings);
        e.StartAtBoot(3);
        Assert.True(e.IsBusy);
        Assert.True(platform.HasRunningTimers);
        e.Dispose();
        Assert.False(platform.HasRunningTimers);
    }

    [Fact]
    public async Task Writes_only_when_text_changes()
    {
        var (e, clock, files, _, _) = Create(TimerKind.Countdown, s => { s.Minutes = 1; });
        e.StartStop();
        await WaitFor(() => files.Writes.Count == 1);
        await Task.Delay(400); // several ticks, same second
        Assert.Single(files.Writes);
        clock.Advance(TimeSpan.FromSeconds(1));
        await WaitFor(() => files.Writes.Count == 2);
        e.StartStop();
    }

    [Fact]
    public async Task Pause_and_resume_keep_remaining_time()
    {
        var (e, clock, files, _, _) = Create(TimerKind.Countdown, s => { s.Minutes = 1; });
        e.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:01:00");
        clock.Advance(TimeSpan.FromSeconds(20));
        await WaitFor(() => files.Last == "Starting in 00:00:40");

        e.PauseResume();
        Assert.Equal(TimerState.Paused, e.State);
        Assert.True(e.CanPauseResume);
        clock.Advance(TimeSpan.FromMinutes(5)); // time passes while paused

        e.PauseResume();
        Assert.Equal(TimerState.Running, e.State);
        // same text as before the pause => no redundant write (legacy behaviour); advance to prove remaining time was kept
        clock.Advance(TimeSpan.FromSeconds(1));
        await WaitFor(() => files.Last == "Starting in 00:00:39");
        e.StartStop();
    }

    [Fact]
    public async Task AddMinute_extends_countdown_and_Reset_restarts()
    {
        var (e, clock, files, _, _) = Create(TimerKind.Countdown, s => { s.Minutes = 1; });
        e.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:01:00");
        e.AddMinutes(1);
        clock.Advance(TimeSpan.FromSeconds(1));
        await WaitFor(() => files.Last == "Starting in 00:01:59");
        e.AddMinutes(-1);
        clock.Advance(TimeSpan.FromSeconds(1));
        await WaitFor(() => files.Last == "Starting in 00:00:58");

        e.Reset();
        await WaitFor(() => files.Last == "Starting in 00:01:00" && e.State == TimerState.Running);
        e.StartStop();
        Assert.Equal(TimerState.Idle, e.State);
        Assert.Equal("", files.Last); // forced stop clears the file like legacy
    }

    [Fact]
    public async Task CountUp_counts_and_add_minute_jumps()
    {
        var (e, clock, files, _, _) = Create(TimerKind.Countup);
        e.StartStop();
        await WaitFor(() => files.Last == "00:00:00");
        clock.Advance(TimeSpan.FromSeconds(61));
        await WaitFor(() => files.Last == "00:01:01");
        e.AddMinutes(1);
        clock.Advance(TimeSpan.FromSeconds(1));
        await WaitFor(() => files.Last == "00:02:02");
        e.StartStop();
    }

    [Fact]
    public async Task CountUp_saves_elapsed_time_and_continues_after_stop_and_dispose()
    {
        var store = new InMemorySettingsStore();
        var global = new GlobalSettings(store, @"C:\out") { IsGold = true };
        var settings = new TimerSettings(store, TimerKind.Countup) { Minutes = 23 * 60 + 12 };
        var clock = new FakeClock();
        var files = new FakeFiles();
        var engine = new TimerEngine(settings, global, new ProEntitlement(global), files, new FakePlatform(), clock);

        engine.StartStop();
        await WaitFor(() => files.Last == "23:12:00");
        clock.Advance(TimeSpan.FromMinutes(48));
        await WaitFor(() => files.Last == "24:00:00");
        engine.StartStop();
        Assert.Equal(24 * 60 * 60, settings.SavedProgressSeconds);

        Assert.True(engine.ContinueFromSavedTime().Applied);
        await WaitFor(() => files.Last == "24:00:00");
        engine.AddMinutes(5);
        await WaitFor(() => files.Last == "24:05:00");
        clock.Advance(TimeSpan.FromSeconds(7));
        await engine.DisposeAsync();
        Assert.Equal(24 * 60 * 60 + 5 * 60 + 7, settings.SavedProgressSeconds);
    }

    [Fact]
    public async Task Countdown_continues_saved_remaining_time_after_reopening_and_clears_it_at_zero()
    {
        var store = new InMemorySettingsStore();
        var global = new GlobalSettings(store, @"C:\out");
        var settings = new TimerSettings(store, TimerKind.Countdown) { Minutes = 2, Seconds = 13 };
        var clock = new FakeClock();
        var files = new FakeFiles();
        var platform = new FakePlatform();
        var pro = new ProEntitlement(global);
        await using (var engine = new TimerEngine(settings, global, pro, files, platform, clock))
        {
            Assert.Equal(CommandStatus.Ignored, engine.ContinueFromSavedTime().Status);
            engine.StartStop();
            clock.Advance(TimeSpan.FromSeconds(40));
            Assert.True(engine.AddMinutes(-1).Applied);
            Assert.True(engine.PauseResume().Applied);
            clock.Advance(TimeSpan.FromHours(1));
            Assert.True(engine.Stop().Applied);
            Assert.Equal(33, settings.SavedProgressSeconds);
        }

        var reopened = new TimerSettings(store, TimerKind.Countdown);
        await using var next = new TimerEngine(reopened, global, pro, files, platform, clock);
        Assert.True(next.ContinueFromSavedTime().Applied);
        await WaitFor(() => files.Last == "Starting in 00:00:33");
        var completed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        next.Completed += (_, _) => completed.TrySetResult();
        clock.Advance(TimeSpan.FromSeconds(33));
        await completed.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(CommandStatus.Ignored, next.ContinueFromSavedTime().Status);
        Assert.Equal(0, reopened.SavedProgressSeconds);

        next.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:02:13");
    }

    [Fact]
    public async Task Clock_time_countdown_saves_on_shutdown_and_continue_does_not_change_the_finish_time()
    {
        var (engine, clock, files, _, settings) = Create(TimerKind.Countdown2, s =>
        {
            s.UseMinutes = false;
            s.FinishAtTime = new TimeSpan(12, 5, 0);
        });
        await using var original = engine;
        engine.StartStop();
        clock.Advance(TimeSpan.FromMinutes(2));
        await engine.DisposeAsync();
        Assert.Equal(180, settings.SavedProgressSeconds);

        var global = new GlobalSettings(new InMemorySettingsStore(), @"C:\out") { IsGold = true };
        await using var reopened = new TimerEngine(settings, global, new ProEntitlement(global), files, new FakePlatform(), clock);
        clock.Advance(TimeSpan.FromMinutes(1));
        Assert.True(reopened.ContinueFromSavedTime().Applied);
        await WaitFor(() => files.Last == "Starting in 00:03:00");
        Assert.True(reopened.Stop().Applied);

        reopened.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:02:00");
    }

    [Fact]
    public async Task Url_Start_while_running_restarts_with_new_duration()
    {
        var (e, clock, files, _, _) = Create(TimerKind.Countdown, s => { s.Minutes = 10; });
        e.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:10:00");
        e.Apply(new UrlCommand(CommandAction.Start, 2, "countdown"));
        await WaitFor(() => files.Last == "Starting in 00:02:00");
        e.Apply(new UrlCommand(CommandAction.Add, 1, "countdown"));
        clock.Advance(TimeSpan.FromSeconds(1));
        await WaitFor(() => files.Last == "Starting in 00:02:59");
        e.Apply(new UrlCommand(CommandAction.Stop, -1, "countdown"));
        Assert.Equal(TimerState.Idle, e.State);
    }

    [Fact]
    public async Task Custom_multi_token_template_advances_each_second()
    {
        var (e, clock, files, _, _) = Create(TimerKind.Countup, s => { s.Output = "{0:mm}:{0:ss}"; });
        e.StartStop();
        await WaitFor(() => files.Last == "00:00");
        clock.Advance(TimeSpan.FromSeconds(1));
        await WaitFor(() => files.Last == "00:01");
        e.StartStop();
    }

    [Fact]
    public void Invalid_template_blocks_start_with_legacy_message()
    {
        var (e, _, _, _, _) = Create(TimerKind.Countdown, s => { s.Output = "{0:zz}"; });
        e.StartStop();
        Assert.Equal(TimerState.Idle, e.State);
        Assert.Equal(OutputFormatter.InvalidFormatMessage, e.CountdownOutput);
    }

    [Fact]
    public async Task Time_timer_renders_clock_and_has_no_pause()
    {
        var prev = System.Globalization.CultureInfo.DefaultThreadCurrentCulture;
        System.Globalization.CultureInfo.DefaultThreadCurrentCulture = System.Globalization.CultureInfo.InvariantCulture;
        try
        {
            var (e, clock, files, _, _) = Create(TimerKind.Time, s => { s.OutputStyle = 3; });
            clock.Now = new DateTime(2026, 1, 1, 21, 10, 5);
            e.StartStop();
            await WaitFor(() => files.Last.Length > 0);
            Assert.Equal("21:10:05", files.Last);
            Assert.False(e.CanPauseResume);
            e.StartStop();
        }
        finally { System.Globalization.CultureInfo.DefaultThreadCurrentCulture = prev; }
    }

    [Fact]
    public async Task Count_up_starts_from_saved_minutes_and_seconds()
    {
        var (engine, clock, files, _, _) = Create(TimerKind.Countup,
            settings => { settings.Minutes = 1439; settings.Seconds = 59; settings.UseMinutes = false; });
        await using var timer = engine;

        timer.StartStop();
        await WaitFor(() => files.Last == "23:59:59");
        clock.Advance(TimeSpan.FromSeconds(1));
        await WaitFor(() => files.Last == "24:00:00");
    }

    [Fact]
    public async Task Styles_are_gated_by_pro()
    {
        var store = new InMemorySettingsStore();
        var global = new GlobalSettings(store, @"C:\out");
        var settings = new TimerSettings(store, TimerKind.Countdown) { OutputStyle = 2, Minutes = 0, Seconds = 30 };
        var pro = new ProEntitlement(global) { ForceProInDebug = false };
        var files = new FakeFiles();
        var e = new TimerEngine(settings, global, pro, files, new FakePlatform(), new FakeClock());
        Assert.Equal(0, e.EffectiveOutputStyle);
        e.StartStop();
        await WaitFor(() => files.Last == "Starting in 00:00:30");
        e.StartStop();

        settings.OutputStyle = OutputFormatter.TotalHoursStyleIndex;
        settings.Minutes = 1500;
        settings.Seconds = 1;
        e.StartStop();
        await WaitFor(() => files.Last == "25:00:01");
        e.StartStop();

        settings.OutputStyle = 2;
        settings.Minutes = 0;
        settings.Seconds = 30;
        global.IsGold = true;
        Assert.Equal(2, e.EffectiveOutputStyle);
        e.StartStop();
        await WaitFor(() => files.Last == "30");
        e.StartStop();
    }

    [Fact]
    public async Task Write_failures_surface_error_after_retries()
    {
        var (e, clock, files, _, _) = Create(TimerKind.Countdown, s => { s.Minutes = 1; });
        files.FailWrites = true;
        e.StartStop();
        for (var i = 0; i < 8; i++) { clock.Advance(TimeSpan.FromSeconds(1)); await Task.Delay(300); } // loop wakes at most every 250 ms
        await WaitFor(() => e.CountdownOutput.Contains("Ensure app has access"));
        e.StartStop();
    }
}


