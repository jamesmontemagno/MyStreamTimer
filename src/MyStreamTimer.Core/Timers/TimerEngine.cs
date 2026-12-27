using MyStreamTimer.Core.Automation;
using MyStreamTimer.Core.Purchases;
using MyStreamTimer.Core.Services;
using MyStreamTimer.Core.Settings;

namespace MyStreamTimer.Core.Timers;

public enum TimerState { Idle, Running, Paused }

/// <summary>
/// Runtime for one timer. A faithful port of the legacy <c>TimerViewModel</c> start/stop/pause/resume/
/// reset/add logic and its 100 ms render loop (write-to-disk only when the rendered text changes),
/// decoupled from any UI framework. All public members must be called from one thread (the UI thread);
/// events are raised on the loop's thread, so consumers must marshal.
/// </summary>
public sealed class TimerEngine : IDisposable, IAsyncDisposable
{
    /// <summary>Upper bound between samples; keeps URL/UI commands responsive even when the next boundary is far away.</summary>
    const int MaxTickMilliseconds = 250;
    /// <summary>Wake slightly after the boundary so truncation lands on the new second.</summary>
    const int BoundaryGuardMilliseconds = 2;

    readonly object locker = new();
    readonly TimerSettings settings;
    readonly GlobalSettings global;
    readonly ProEntitlement pro;
    readonly IFileOutputService files;
    readonly ITimerPlatform platform;
    readonly IClock clock;

    DateTime startTime;
    DateTime endTime;
    bool currentIsDown;
    bool currentShowAmPm;
    float currentMinutes;
    string currentFinished = string.Empty, currentOutput = string.Empty, currentFileName = string.Empty;
    int currentOutputStyle;
    bool currentBeepAtZero;
    EndSoundSelection currentSound = EndSoundSelection.Default;
    TimeSpan currentSoundAt;
    TimeSpan prevUpElapsed;
    bool hasPrevUpElapsed;
    bool countUpSoundPlayed;
    float bootMins = -1;
    long extraTicksForUp;
    bool firstTime = true;
    int errors;
    long lastFaultTimestamp;
    TimeSpan prevTime = TimeSpan.FromDays(1);
    DateTime prevDateTime;
    CancellationTokenSource? loopCts;
    Task? loopTask;
    readonly List<Task> pendingLoops = [];
    bool disposed;
    bool outputNeedsClear;
    string countdownOutput = string.Empty;

    public TimerEngine(TimerSettings settings, GlobalSettings global, ProEntitlement pro,
        IFileOutputService files, ITimerPlatform platform, IClock? clock = null)
    {
        this.settings = settings;
        this.global = global;
        this.pro = pro;
        this.files = files;
        this.platform = platform;
        this.clock = clock ?? SystemClock.Instance;
        Kind = settings.Kind;
        IsDown = Kind.IsCountdown();
        IsTime = Kind.IsTime();
        prevDateTime = this.clock.Now;

        files.EnsureFile(global.DirectoryPath, settings.FileName);
    }

    public TimerKind Kind { get; }
    public TimerSettings Settings => settings;
    public bool IsDown { get; }
    public bool IsTime { get; }
    public bool RequiresPro => Kind.RequiresPro();

    public TimerState State { get; private set; } = TimerState.Idle;
    public bool IsBusy => State == TimerState.Running;
    public bool CanPauseResume { get; private set; }

    /// <summary>Last rendered text (or an error message), mirrors legacy <c>CountdownOutput</c>.</summary>
    public string CountdownOutput
    {
        get => countdownOutput;
        private set
        {
            if (countdownOutput == value) return;
            countdownOutput = value;
            TextChanged?.Invoke(this, value);
        }
    }

    /// <summary>Effective output style honouring Pro gating (non-Pro is always Custom), like legacy.</summary>
    public int EffectiveOutputStyle => pro.IsPro || (!IsTime && OutputFormatter.IsFreeElapsedStyle(settings.OutputStyle))
        ? settings.OutputStyle
        : 0;

    public event EventHandler<string>? TextChanged;
    public event EventHandler? StateChanged;
    /// <summary>Raised when a countdown reaches zero (after the finish text is written).</summary>
    public event EventHandler? Completed;
    public event EventHandler<Exception>? Faulted;

    // ---------------- Commands ----------------

    public void StartStop() => ExecuteStartStop(true);

    /// <summary>Starts from saved countdown remaining time or count-up elapsed time, without changing settings.</summary>
    public CommandResult ContinueFromSavedTime()
    {
        lock (locker)
        {
            if (disposed)
                return ShuttingDown;
            if (IsTime || State != TimerState.Idle)
                return new(CommandStatus.Ignored, "Only a stopped countdown or count-up can continue from its saved time.");

            var savedSeconds = settings.SavedProgressSeconds;
            if (savedSeconds <= 0)
                return new(CommandStatus.Ignored, "There is no saved time to continue.");

            if (IsDown)
                return ExecuteStartStop(countdownSeconds: savedSeconds);

            try
            {
                var ticks = checked(savedSeconds * TimeSpan.TicksPerSecond);
                _ = clock.Now.AddTicks(ticks);
                extraTicksForUp = ticks;
                bootMins = -1;
                var result = ExecuteStartStop();
                if (!result.Applied)
                    extraTicksForUp = 0;
                return result;
            }
            catch (Exception ex) when (ex is ArgumentOutOfRangeException or OverflowException)
            {
                extraTicksForUp = 0;
                return InvalidDuration;
            }
        }
    }

    /// <summary>
    /// Forces the timer to Idle regardless of state (Running or Paused), clearing the output file like a
    /// legacy forced stop. An Idle timer only retries a previously failed output clear.
    /// </summary>
    public CommandResult Stop()
    {
        lock (locker)
        {
            if (disposed)
                return ShuttingDown;
            if (State == TimerState.Running)
                return ExecuteStartStop(true);

            if (State == TimerState.Paused || outputNeedsClear)
            {
                if (Kind.IsCountUp() && State == TimerState.Paused)
                    SaveProgress(TimeSpan.FromTicks(extraTicksForUp));
                StopLoop();
                bootMins = -1;
                extraTicksForUp = 0;
                currentMinutes = 0;
                firstTime = true;
                State = TimerState.Idle;
                CanPauseResume = false;
                outputNeedsClear = true;
                try
                {
                    currentFileName = files.PrepareTarget(global.DirectoryPath, settings.FileName);
                    outputNeedsClear = !WriteTimeToDisk(string.Empty);
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or System.Security.SecurityException)
                {
                    ReportFault(ex);
                }
                var result = outputNeedsClear ? ClearFailed : CommandResult.Success;
                CountdownOutput = result.Applied ? string.Empty : $"INIT: {result.Message}";
                StateChanged?.Invoke(this, EventArgs.Empty);
                return result;
            }
            return new(CommandStatus.Ignored, "The timer is already stopped.");
        }
    }

    /// <summary>Toggle pause/resume, reporting rejected transitions. Clock timers do not support pausing.</summary>
    public CommandResult PauseResume()
    {
        if (IsTime)
            return new(CommandStatus.Ignored, "Clock timers do not support pause or resume.");

        lock (locker)
        {
            var prevBusy = IsBusy;
            var result = ExecuteStartStop();
            if (!result.Applied)
                return result;

            if (prevBusy)
            {
                if (currentIsDown)
                {
                    var remaining = endTime - clock.Now;
                    bootMins = (float)remaining.TotalMinutes;
                    SaveProgress(remaining);
                }
                else
                {
                    var elapsed = clock.Now.AddTicks(extraTicksForUp) - startTime;
                    extraTicksForUp = elapsed.Ticks;
                    SaveProgress(elapsed);
                }
                State = TimerState.Paused;
            }

            CanPauseResume = true;
            StateChanged?.Invoke(this, EventArgs.Empty);
            return result;
        }
    }

    /// <summary>Restart a running timer with its configured duration; propagate stop or restart rejection.</summary>
    public CommandResult Reset()
    {
        lock (locker)
        {
            if (!IsBusy)
                return new(CommandStatus.Ignored, "Start the timer before resetting it.");
            if (!TryCalculateTiming(-1, 0, out _))
                return InvalidDuration;
            var result = ExecuteStartStop(true);
            return result.Applied ? ExecuteStartStop(true) : result;
        }
    }

    public CommandResult AddMinutes(double minutes)
    {
        if (!IsBusy || minutes == 0)
            return new(CommandStatus.Ignored, "Start the timer before adjusting its time.");
        return AdjustMinutes(minutes);
    }

    /// <summary>Apply a parsed URL command (legacy <c>Init</c>).</summary>
    public CommandResult Apply(UrlCommand command)
    {
        if (!command.IsValid || command.Kind != Kind || !float.IsFinite(command.Minutes))
            return new(CommandStatus.Rejected, "The timer command is invalid.");

        lock (locker)
        {
            if (disposed)
                return ShuttingDown;
            switch (command.Action)
            {
                case CommandAction.Start:
                    if (command.Minutes < 0 && command.Minutes != -1)
                        return InvalidDuration;
                    if (!TryCalculateTiming(command.Minutes, extraTicksForUp, out _))
                        return InvalidDuration;
                    if (IsBusy)
                    {
                        var result = ExecuteStartStop();
                        if (!result.Applied)
                            return result;
                    }
                    bootMins = command.Minutes;
                    return ExecuteStartStop();
                case CommandAction.Pause:
                    if (IsTime || IsBusy)
                        return PauseResume();
                    break;
                case CommandAction.Resume:
                    if (IsTime || State == TimerState.Paused)
                        return PauseResume();
                    break;
                case CommandAction.Reset:
                    return Reset();
                case CommandAction.Add when command.Minutes > 0:
                    return AdjustMinutes(command.Minutes);
                case CommandAction.Subtract when command.Minutes > 0:
                    return AdjustMinutes(-command.Minutes);
                case CommandAction.Stop:
                    return Stop();
            }
            return new(CommandStatus.Ignored, "The timer is not in a state that accepts this command.");
        }
    }

    static CommandResult InvalidDuration => new(CommandStatus.Rejected, "The duration is outside the supported date range.");
    static CommandResult ShuttingDown => new(CommandStatus.Rejected, "The timer is shutting down.");
    static CommandResult ClearFailed => new(CommandStatus.Rejected, "The timer stopped, but its output file could not be cleared. Check Settings.");

    CommandResult AdjustMinutes(double minutes)
    {
        if (!double.IsFinite(minutes))
            return InvalidDuration;
        lock (locker)
        {
            if (IsDown && endTime == default)
                return new(CommandStatus.Ignored, "Start this countdown before adjusting its time.");
            try
            {
                if (IsDown)
                {
                    endTime = endTime.AddMinutes(minutes);
                    if (IsBusy)
                        SaveProgress(endTime - clock.Now);
                }
                else
                {
                    var ticks = checked(extraTicksForUp + TimeSpan.FromMinutes(minutes).Ticks);
                    var adjustedNow = clock.Now.AddTicks(ticks);
                    extraTicksForUp = ticks;
                    if (Kind.IsCountUp() && IsBusy)
                        SaveProgress(adjustedNow - startTime);
                }
                return CommandResult.Success;
            }
            catch (Exception ex) when (ex is ArgumentOutOfRangeException or OverflowException)
            {
                return InvalidDuration;
            }
        }
    }

    /// <summary>Used for auto-start / boot-from-URL at construction time.</summary>
    public CommandResult StartAtBoot(float minutes = -1)
    {
        if (!TryCalculateTiming(minutes, extraTicksForUp, out _))
            return InvalidDuration;
        bootMins = minutes;
        return ExecuteStartStop();
    }

    // ---------------- Core start/stop ----------------

    readonly record struct RunTiming(float Minutes, DateTime Start, DateTime End);

    bool TryCalculateTiming(float minutes, long extraTicks, out RunTiming timing, long? countdownSeconds = null)
    {
        timing = default;
        if (!float.IsFinite(minutes))
            return false;
        try
        {
            var now = clock.Now;
            if (countdownSeconds is long savedSeconds)
            {
                timing = new((float)(savedSeconds / 60.0), now, now.AddSeconds(savedSeconds));
                return true;
            }

            var effectiveExtraTicks = minutes >= 0 ? 0 : extraTicks;
            var seconds = 0;
            if (minutes < 0)
            {
                if (effectiveExtraTicks > 0)
                    minutes = 0;
                else if (Kind.IsCountUp() || settings.UseMinutes)
                {
                    minutes = settings.Minutes;
                    seconds = settings.Seconds;
                }
                else
                {
                    var finishAt = settings.FinishAtTime;
                    minutes = (float)(finishAt > now.TimeOfDay
                        ? finishAt.TotalMinutes - now.TimeOfDay.TotalMinutes
                        : 1440.0 - now.TimeOfDay.TotalMinutes + finishAt.TotalMinutes);
                }
            }
            _ = now.AddTicks(effectiveExtraTicks);
            var start = !IsDown && !IsTime ? now.AddMinutes(-minutes).AddSeconds(-seconds) : now;
            timing = new(minutes, start, now.AddMinutes(minutes).AddSeconds(seconds));
            return true;
        }
        catch (Exception ex) when (ex is ArgumentOutOfRangeException or OverflowException)
        {
            return false;
        }
    }

    CommandResult ExecuteStartStop(bool forceReset = false, long? countdownSeconds = null)
    {
        RunTiming timing = default;
        bool wasBusy;
        lock (locker)
        {
            if (disposed)
                return ShuttingDown;
            // Completion may run during target preparation; keep the chosen transition and its timing together.
            wasBusy = IsBusy;
            if (wasBusy && forceReset && !IsTime)
                SaveProgress(IsDown ? endTime - clock.Now : GetCountUpElapsed());
            if (!wasBusy && !TryCalculateTiming(forceReset ? -1 : bootMins, forceReset ? 0 : extraTicksForUp,
                    out timing, countdownSeconds))
            {
                CountdownOutput = $"INIT: {InvalidDuration.Message}";
                return InvalidDuration;
            }
        }

        if (EffectiveOutputStyle == 0 && !IsTime && !OutputFormatter.IsValidTemplate(settings.Output))
        {
            CountdownOutput = OutputFormatter.InvalidFormatMessage;
            return new(CommandStatus.Rejected, OutputFormatter.InvalidFormatMessage);
        }

        string preparedFileName;
        try
        {
            preparedFileName = files.PrepareTarget(global.DirectoryPath, settings.FileName);
        }
        catch (Exception ex)
        {
            CountdownOutput = $"INIT: {ex.Message} | Ensure app has access to this directory. Go to Settings to set a valid directory.";
            return new(CommandStatus.Rejected, "The output directory could not be accessed. Check Settings.");
        }

        lock (locker)
        {
            if (disposed)
                return ShuttingDown;
            StopLoop();
            currentFileName = preparedFileName;
            if (forceReset)
            {
                bootMins = -1;
                extraTicksForUp = 0;
                currentMinutes = 0;
                firstTime = true;
            }

            State = wasBusy ? TimerState.Idle : TimerState.Running;

            var result = CommandResult.Success;
            if (forceReset && wasBusy)
            {
                outputNeedsClear = !WriteTimeToDisk(string.Empty);
                if (outputNeedsClear)
                    result = ClearFailed;
                CanPauseResume = false;
                CountdownOutput = result.Applied ? string.Empty : $"INIT: {result.Message}";
            }

            if (!wasBusy)
                platform.StartActivity(Kind.Id());
            else
                platform.StopActivity(Kind.Id());

            if (wasBusy)
            {
                StateChanged?.Invoke(this, EventArgs.Empty);
                return result;
            }

            CanPauseResume = !IsTime;

            currentFinished = settings.Finish;
            currentIsDown = IsDown;
            currentShowAmPm = settings.ShowAmPm;
            var isResume = bootMins < 0 && extraTicksForUp > 0;
            if (!isResume)
                countUpSoundPlayed = false; // once per run; a resumed count-up keeps its played state
            if (bootMins >= 0)
            {
                extraTicksForUp = 0;
                bootMins = -1;
            }
            currentMinutes = timing.Minutes;

            currentOutput = OutputFormatter.NormalizeTemplate(settings.Output);
            currentBeepAtZero = settings.MakeSound;
            currentSound = settings.EndSoundSelection;
            currentSoundAt = settings.SoundAt;
            hasPrevUpElapsed = false;
            currentOutputStyle = EffectiveOutputStyle;

            startTime = timing.Start;
            endTime = timing.End;
            if (!IsTime)
                SaveProgress(IsDown ? endTime - startTime : GetCountUpElapsed());
            prevTime = TimeSpan.FromDays(1);
            firstTime = true;

            StateChanged?.Invoke(this, EventArgs.Empty);

            loopCts = new CancellationTokenSource();
            var token = loopCts.Token;
            outputNeedsClear = false;
            pendingLoops.RemoveAll(task => task.IsCompletedSuccessfully);
            loopTask = Task.Run(() => UpdateLoop(token), CancellationToken.None);
            return CommandResult.Success;
        }
    }

    void StopLoop()
    {
        if (loopCts is { } cancellation)
        {
            cancellation.Cancel();
            if (loopTask is { } task)
            {
                pendingLoops.Add(task);
                _ = task.ContinueWith(_ => cancellation.Dispose(),
                    CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
            }
            else
                cancellation.Dispose();
        }
        loopCts = null;
        loopTask = null;
    }

    async Task UpdateLoop(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            var delayMs = MaxTickMilliseconds;
            try
            {
                var now = clock.Now;
                string? text = null;

                if (currentIsDown)
                {
                    TimeSpan elapsed;
                    lock (locker)
                    {
                        if (token.IsCancellationRequested)
                            return;
                        now = clock.Now;
                        elapsed = endTime - now;
                        SaveProgress(elapsed);
                    }

                    if (elapsed <= TimeSpan.Zero)
                    {
                        lock (locker)
                        {
                            if (token.IsCancellationRequested)
                                return;
                            if (now < endTime)
                                continue;
                            text = currentFinished;
                            if (!WriteTimeToDisk(text, token))
                                goto Delay;
                            if (token.IsCancellationRequested)
                                return;
                            // stop (not a forceReset — keeps the finish text on screen)
                            State = TimerState.Idle;
                            CanPauseResume = false;
                            platform.StopActivity(Kind.Id());
                            CountdownOutput = text;
                            StateChanged?.Invoke(this, EventArgs.Empty);
                            Completed?.Invoke(this, EventArgs.Empty);
                            // Beep fire-and-forget so a Start issued during the beep can never race this loop's CTS;
                            // StopLoop() is the only place that clears loopCts.
                            if (currentBeepAtZero)
                                _ = platform.BeepAsync(currentSound);
                        }
                        return;
                    }

                    delayMs = MillisUntilNextSecondBoundaryDown(elapsed);
                    if (SameSecond(prevTime, elapsed) && !firstTime)
                        goto Delay;
                    firstTime = false;
                    prevTime = elapsed;
                    text = OutputFormatter.FormatElapsed(elapsed, currentOutputStyle, currentOutput);
                }
                else if (IsTime)
                {
                    var minuteRes = OutputFormatter.TimeStyleIsMinuteResolution(currentOutputStyle);
                    delayMs = minuteRes
                        ? (int)(60_000 - (now.TimeOfDay.TotalMilliseconds % 60_000))
                        : 1000 - now.Millisecond;
                    var same = minuteRes
                        ? prevDateTime.Minute == now.Minute && prevDateTime.Hour == now.Hour
                        : prevDateTime.Second == now.Second && prevDateTime.Minute == now.Minute && prevDateTime.Hour == now.Hour;
                    if (same && !firstTime)
                        goto Delay;
                    firstTime = false;
                    prevDateTime = now;
                    text = OutputFormatter.FormatTime(now, currentOutputStyle, currentShowAmPm);
                }
                else
                {
                    TimeSpan elapsed;
                    lock (locker)
                    {
                        if (token.IsCancellationRequested)
                            return;
                        elapsed = clock.Now.AddTicks(extraTicksForUp) - startTime;
                        SaveProgress(elapsed);
                    }
                    // The first sample after a start/resume only establishes the baseline, so a count-up that is
                    // already past its target never plays; afterwards it plays the first time the target is crossed.
                    if (currentBeepAtZero && !countUpSoundPlayed && hasPrevUpElapsed && ShouldPlayCountUpSound(prevUpElapsed, elapsed, currentSoundAt))
                    {
                        countUpSoundPlayed = true;
                        _ = platform.BeepAsync(currentSound);
                    }
                    prevUpElapsed = elapsed;
                    hasPrevUpElapsed = true;
                    delayMs = 1000 - (int)(elapsed.TotalMilliseconds % 1000);
                    if (SameSecond(prevTime, elapsed) && !firstTime)
                        goto Delay;
                    firstTime = false;
                    prevTime = elapsed;
                    text = OutputFormatter.FormatElapsed(elapsed, currentOutputStyle, currentOutput);
                }

                if (token.IsCancellationRequested)
                    return;
                if (text is not null && text != CountdownOutput)
                {
                    if (WriteTimeToDisk(text, token) && !token.IsCancellationRequested)
                        CountdownOutput = text;
                    else
                        firstTime = true;
                }
            }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine($"TimerEngine[{Kind}] loop error: {ex}");
                ReportFault(ex);
            }

        Delay:
            if (token.IsCancellationRequested)
                return;
            // Sleep until just past the next boundary of the displayed value (never longer than MaxTick), so a second
            // change is never sampled late or skipped — unlike a fixed 100 ms poll subject to timer-resolution jitter.
            var wait = Math.Clamp(delayMs + BoundaryGuardMilliseconds, 1, MaxTickMilliseconds);
            try { await Task.Delay(wait, token).ConfigureAwait(false); }
            catch (OperationCanceledException) { return; }
        }
    }

    /// <summary>True when a count-up moved from before <paramref name="target"/> to at/after it. A zero target never plays.</summary>
    public static bool ShouldPlayCountUpSound(TimeSpan previous, TimeSpan current, TimeSpan target) =>
        target > TimeSpan.Zero && previous < target && current >= target;

    /// <summary>ms until a counting-down TimeSpan drops to the next whole second (its fractional part).</summary>
    static int MillisUntilNextSecondBoundaryDown(TimeSpan remaining)
    {
        var frac = (int)(remaining.TotalMilliseconds % 1000);
        return frac <= 0 ? 1000 : frac;
    }

    static bool SameSecond(TimeSpan a, TimeSpan b) =>
        a.Seconds == b.Seconds && a.Minutes == b.Minutes && a.Hours == b.Hours && a.Days == b.Days;

    TimeSpan GetCountUpElapsed() =>
        State == TimerState.Paused
            ? TimeSpan.FromTicks(extraTicksForUp)
            : clock.Now.AddTicks(extraTicksForUp) - startTime;

    void SaveProgress(TimeSpan progress)
    {
        var seconds = Math.Max(0, progress.Ticks / TimeSpan.TicksPerSecond);
        if (IsDown && progress.Ticks % TimeSpan.TicksPerSecond > 0)
            seconds++;
        if (settings.SavedProgressSeconds != seconds)
            settings.SavedProgressSeconds = seconds;
    }

    bool WriteTimeToDisk(string text, CancellationToken token = default)
    {
        if (token.IsCancellationRequested)
            return false;
        try
        {
            files.Write(currentFileName, text);
            errors = 0;
            return true;
        }
        catch (Exception ex)
        {
            if (token.IsCancellationRequested)
                return false;
            errors++;
            if (errors == 1)
                ReportFault(ex);
            if (errors == 1)
                return WriteTimeToDisk(text, token);
            if (errors > 5)
                CountdownOutput = $"{ex.Message} | Ensure app has access to this directory. Go to Settings to set a valid directory.";
            return false;
        }
    }

    void ReportFault(Exception exception)
    {
        var now = System.Diagnostics.Stopwatch.GetTimestamp();
        if (lastFaultTimestamp != 0 && System.Diagnostics.Stopwatch.GetElapsedTime(lastFaultTimestamp, now) < TimeSpan.FromMinutes(1))
            return;
        lastFaultTimestamp = now;
        Faulted?.Invoke(this, exception);
    }

    public void Dispose()
    {
        lock (locker)
        {
            if (disposed)
                return;
            if (IsDown && IsBusy)
                SaveProgress(endTime - clock.Now);
            else if (Kind.IsCountUp() && State is TimerState.Running or TimerState.Paused)
                SaveProgress(GetCountUpElapsed());
            disposed = true;
            StopLoop();
            State = TimerState.Idle;
            CanPauseResume = false;
            platform.StopActivity(Kind.Id());
        }
    }

    /// <summary>Cancels every loop generation and drains pending writes without clearing the last output.</summary>
    public ValueTask DisposeAsync()
    {
        lock (locker)
        {
            Dispose();
            return new(Task.WhenAll(pendingLoops));
        }
    }
}
