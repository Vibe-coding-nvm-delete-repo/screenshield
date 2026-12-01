using System.IO;
using DiscordShield.Core;
using DiscordShield.UI;
using Xunit;

namespace DiscordShield.Tests;

/// <summary>
/// Real-seam regression tests proving each bug found in the deep audit fails red before the fix
/// and passes green after the root-cause fix.
/// </summary>
public sealed class DeepAuditRegressionTests
{
    private static readonly ScreenSnapshot PrimaryScreen = new(@"\\.\DISPLAY1", true, new Rectangle(0, 0, 1920, 1080));
    private static readonly ScreenSnapshot SecondaryScreen1 = new(@"\\.\DISPLAY2", false, new Rectangle(1920, 0, 1920, 1080));
    private static readonly ScreenSnapshot SecondaryScreen2 = new(@"\\.\DISPLAY3", false, new Rectangle(3840, 0, 1920, 1080));

    // Bug 2: Minimized blocked app still shows an icon on the Windows taskbar, so Auto-Hide Taskbar must stay active.
    [Fact]
    public void Bug2_MinimizedBlockedWindow_StillHidesTaskbarWhileNotReTriggeringMinimizeActions()
    {
        var engine = new WindowGuardEngine(selfProcessId: 999);
        var settings = new AppSettings
        {
            NativeGuardEnabled = true,
            OnlyActWhenUpworkRunning = true,
            AlwaysHideTaskbarWhenBlockedOpen = true,
            NativeGuardAction = NativeGuardAction.AutoMinimize,
            ProtectedProcessNames = ["Discord"]
        };

        // Windows sets minimized windows to (-32000, -32000, 160, 28) with IsVisible=true, IsMinimized=true.
        var minimizedDiscord = new WindowSnapshot(
            new IntPtr(101),
            300,
            "Discord",
            "Discord",
            IsVisible: true,
            IsMinimized: true,
            Bounds: new Rectangle(-32000, -32000, 160, 28));

        GuardEvaluation eval = engine.Evaluate(
            [minimizedDiscord],
            ["Discord", "Upwork"],
            [PrimaryScreen],
            settings,
            DateTimeOffset.UtcNow);

        Assert.Empty(eval.ExposedNativeWindows);
        Assert.Empty(eval.Actions);
        Assert.True(eval.ShouldHideTaskbar, "Taskbar must stay hidden while a blocked app is minimized with a taskbar button.");
    }

    // Bug 3A: Version numbers, currency amounts, and filenames in tab titles must NOT be extracted as domains.
    [Theory]
    [InlineData("Release v2.1.0 - Discord - Google Chrome", "discord.com")]
    [InlineData("C# 12.0 Guide - Discord - Microsoft Edge", "discord.com")]
    [InlineData("Budget $19.99 - Google Sheets - Google Chrome", "Google Sheets")]
    [InlineData("report.pdf - Google Drive - Google Chrome", "Google Drive")]
    public void Bug3A_ExtractSiteKeyFromTitle_IgnoresVersionNumbersPricesAndFilenames(string title, string expected)
    {
        string actual = ActiveCatalogService.ExtractSiteKeyFromTitle(title);
        Assert.Equal(expected, actual);
    }

    // Bug 3B: Subdomain blocking must not false-positive on unrelated words ("mail" in "Email", "docs" in "React Docs"),
    // and web/app subdomains (web.whatsapp.com, app.slack.com) must still match their brand titles.
    [Theory]
    [InlineData("Upwork Email Settings - Google Chrome", "mail.google.com", false)]
    [InlineData("React Docs - Getting Started - Google Chrome", "docs.google.com", false)]
    [InlineData("Inbox (3) - Gmail - Google Chrome", "mail.google.com", true)]
    [InlineData("WhatsApp - Google Chrome", "web.whatsapp.com", true)]
    [InlineData("Slack | #general - Google Chrome", "app.slack.com", true)]
    public void Bug3B_MatchesBlockedSite_AvoidsSubdomainFalsePositivesAndMatchesBrandSubdomains(
        string windowTitle,
        string blockedDomain,
        bool expectedMatch)
    {
        bool actual = ActiveCatalogService.MatchesBlockedSite(windowTitle, [blockedDomain]);
        Assert.Equal(expectedMatch, actual);
    }

    // Bug 4C: Startup toggle synced from registry must allow disabling on first click even if settings.json had false.
    [Fact]
    public void Bug4C_StartupToggle_CanDisableExistingRegistryEntryOnFirstToggle()
    {
        Exception? ex = null;
        var sta = new Thread(() =>
        {
            try
            {
                var fakeStartup = new FakeStartupService(initiallyEnabled: true);
                var settings = new AppSettings { RunAtWindowsStartup = false }; // Out of sync with registry!
                using var history = new HistoryStore(filePath: null, loadExisting: false);

                using var form = new MainForm(
                    settings,
                    new CaptureExclusionService(),
                    new Win32WindowInspector(),
                    new UpworkAutomationHelper(),
                    taskbarShield: new TaskbarShieldService(() => false, _ => true),
                    initialPalette: DesignTokens.Dark,
                    autoRefreshOnShow: false,
                    startupService: fakeStartup,
                    historyStore: history,
                    persistSettings: false);
                form.CreateControl();

                TactileToggle startupToggle = form.InteractiveControls
                    .OfType<TactileToggle>()
                    .Single(t => t.Text.Contains("Start quietly", StringComparison.OrdinalIgnoreCase));

                Assert.True(startupToggle.Checked);

                // User clicks to turn startup OFF
                startupToggle.Checked = false;

                Assert.False(fakeStartup.Enabled, "Registry startup entry must be disabled on first toggle off.");
                Assert.False(settings.RunAtWindowsStartup);
            }
            catch (Exception e) { ex = e; }
        });
        sta.SetApartmentState(ApartmentState.STA);
        sta.Start();
        sta.Join(TimeSpan.FromSeconds(10));
        Assert.Null(ex);
    }

    // Bug 5A: In-app updater default URL must point to /releases/latest (not hardcoded /releases/tags/v2.1.0).
    [Fact]
    public void Bug5A_AppUpdateService_UsesLatestReleaseEndpoint()
    {
        Assert.EndsWith("/releases/latest", AppUpdateService.DefaultReleaseApiUrl, StringComparison.OrdinalIgnoreCase);
    }

    // Bug 6: UpworkScreenshotWatcher must never show "Last SS: 0m ago" between 45s and 59s,
    // and GetDefaultUpworkDirectories must not register overlapping parent + child directories.
    [Fact]
    public void Bug6_UpworkScreenshotWatcher_Formats50SecondsWithoutZeroMinutesAndAvoidsDuplicateNestedDirs()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"upwork-ss-bug6-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        try
        {
            using var signal = new ManualResetEventSlim(false);
            using var watcher = new UpworkScreenshotWatcher([dir], debounce: TimeSpan.FromMilliseconds(50));
            watcher.ScreenshotDetected += _ => signal.Set();

            File.WriteAllBytes(Path.Combine(dir, "shot.png"), [0x89, 0x50, 0x4E, 0x47]);
            Assert.True(signal.Wait(TimeSpan.FromSeconds(5)));

            DateTimeOffset detected = watcher.LastScreenshotAt!.Value;
            string formatted50s = watcher.FormatLastScreenshot(detected.AddSeconds(50));
            Assert.DoesNotContain("0m ago", formatted50s);

            IReadOnlyList<string> defaults = UpworkScreenshotWatcher.GetDefaultUpworkDirectories();
            for (int i = 0; i < defaults.Count; i++)
            {
                for (int j = 0; j < defaults.Count; j++)
                {
                    if (i == j) continue;
                    string parentPrefix = defaults[i].TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
                    Assert.False(
                        defaults[j].StartsWith(parentPrefix, StringComparison.OrdinalIgnoreCase),
                        $"Redundant nested watch directory: '{defaults[j]}' is already covered by '{defaults[i]}'.");
                }
            }
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true);
        }
    }

    // Bug 7: HistoryStore.Record followed immediately by Dispose must never drop entries.
    [Fact]
    public void Bug7_HistoryStore_Dispose_PersistsRapidBurstWithoutDrops()
    {
        string tempFile = Path.Combine(Path.GetTempPath(), $"screenshield-hist-burst-{Guid.NewGuid():N}.jsonl");
        try
        {
            using (var store = new HistoryStore(tempFile, maxEntries: 500, loadExisting: false))
            {
                for (int i = 0; i < 25; i++)
                {
                    store.Record(HistoryEventType.Guard, "Discord", $"Burst event #{i}");
                }

                // Immediately dispose without waiting manually — Dispose must drain pending writes cleanly
            }

            using var reloaded = new HistoryStore(tempFile, maxEntries: 500, loadExisting: true);
            Assert.Equal(25, reloaded.Count);
        }
        finally
        {
            if (File.Exists(tempFile)) File.Delete(tempFile);
        }
    }

    // Bug 8: On a 3-monitor setup, a blocked window already on SecondaryScreen2 must NOT be moved to SecondaryScreen1.
    [Fact]
    public void Bug8_MoveToSecondaryMonitor_DoesNotMoveWindowAlreadyOnAnotherSecondaryMonitor()
    {
        var engine = new WindowGuardEngine(selfProcessId: 999);
        var settings = new AppSettings
        {
            OnlyActWhenUpworkRunning = false,
            NativeGuardAction = NativeGuardAction.MoveToSecondaryMonitor,
            ProtectedProcessNames = ["Discord"]
        };

        var onThirdMonitor = new WindowSnapshot(
            new IntPtr(55),
            300,
            "Discord",
            "Discord",
            IsVisible: true,
            IsMinimized: false,
            Bounds: new Rectangle(4000, 150, 900, 700));

        GuardEvaluation eval = engine.Evaluate(
            [onThirdMonitor],
            ["Discord"],
            [PrimaryScreen, SecondaryScreen1, SecondaryScreen2],
            settings,
            DateTimeOffset.UtcNow);

        Assert.Empty(eval.Actions);
    }

    // Bug 1 & Bug 4B: Pending debounced save flushes synchronously to custom settingsPath on close
    // (never lost on immediate exit and never touching live %LOCALAPPDATA%\ScreenShield\settings.json).
    [Fact]
    public void Bug1And4B_MainForm_FlushesPendingSettingsOnImmediateCloseToIsolatedPath()
    {
        string tempSettings = Path.Combine(Path.GetTempPath(), $"screenshield-settings-{Guid.NewGuid():N}.json");
        try
        {
            Exception? ex = null;
            var sta = new Thread(() =>
            {
                try
                {
                    var settings = new AppSettings { MinimizeToTrayOnClose = false };
                    using var history = new HistoryStore(filePath: null, loadExisting: false);
                    using var form = new MainForm(
                        settings,
                        new CaptureExclusionService(),
                        new Win32WindowInspector(),
                        new UpworkAutomationHelper(),
                        taskbarShield: new TaskbarShieldService(() => false, _ => true),
                        initialPalette: DesignTokens.Dark,
                        autoRefreshOnShow: false,
                        historyStore: history,
                        settingsPath: tempSettings,
                        persistSettings: true);
                    form.CreateControl();

                    // Make a change and close IMMEDIATELY (before 120ms debounce fires)
                    Assert.True(form.AddCustomBlockedSite("notion.so"));
                    form.Close();
                }
                catch (Exception e) { ex = e; }
            });
            sta.SetApartmentState(ApartmentState.STA);
            sta.Start();
            sta.Join(TimeSpan.FromSeconds(10));
            Assert.Null(ex);

            Assert.True(File.Exists(tempSettings), "Pending settings save must flush synchronously on close.");
            var (reloaded, warning) = AppSettings.Load(tempSettings);
            Assert.Null(warning);
            Assert.Contains("notion.so", reloaded.BlockedDomains);
        }
        finally
        {
            if (File.Exists(tempSettings)) File.Delete(tempSettings);
        }
    }

    // Bug 4A: AppSettings.Clone isolates mutable lists so background guard sweeps cannot race UI edits.
    [Fact]
    public void Bug4A_AppSettingsClone_IsolatesMutableLists()
    {
        var original = new AppSettings();
        AppSettings clone = original.Clone();

        original.ProtectedProcessNames.Add("Telegram");
        original.BlockedDomains.Add("reddit.com");
        original.UpworkProcessNames.Add("Hubstaff");

        Assert.DoesNotContain("Telegram", clone.ProtectedProcessNames);
        Assert.DoesNotContain("reddit.com", clone.BlockedDomains);
        Assert.DoesNotContain("Hubstaff", clone.UpworkProcessNames);
    }

    // Bug 4D: Saving settings during Snooze must NOT permanently persist ExcludeWrapperFromCapture=false.
    [Fact]
    public void Bug4D_SnoozeProtection_DoesNotPersistTemporaryPauseToDisk()
    {
        string tempSettings = Path.Combine(Path.GetTempPath(), $"screenshield-snooze-{Guid.NewGuid():N}.json");
        try
        {
            Exception? ex = null;
            var sta = new Thread(() =>
            {
                try
                {
                    var settings = new AppSettings { ExcludeWrapperFromCapture = true, MinimizeToTrayOnClose = false };
                    using var history = new HistoryStore(filePath: null, loadExisting: false);
                    using var form = new MainForm(
                        settings,
                        new CaptureExclusionService(),
                        new Win32WindowInspector(),
                        new UpworkAutomationHelper(),
                        taskbarShield: new TaskbarShieldService(() => false, _ => true),
                        initialPalette: DesignTokens.Dark,
                        autoRefreshOnShow: false,
                        historyStore: history,
                        settingsPath: tempSettings,
                        persistSettings: true);
                    form.CreateControl();

                    form.SnoozeProtection(TimeSpan.FromMinutes(15));
                    Assert.True(form.AddCustomBlockedSite("x.com"));
                    form.Close();
                }
                catch (Exception e) { ex = e; }
            });
            sta.SetApartmentState(ApartmentState.STA);
            sta.Start();
            sta.Join(TimeSpan.FromSeconds(10));
            Assert.Null(ex);

            var (reloaded, warning) = AppSettings.Load(tempSettings);
            Assert.Null(warning);
            Assert.True(reloaded.ExcludeWrapperFromCapture, "Temporary snooze must not overwrite ExcludeWrapperFromCapture=true on disk.");
            Assert.Contains("x.com", reloaded.BlockedDomains);
        }
        finally
        {
            if (File.Exists(tempSettings)) File.Delete(tempSettings);
        }
    }

    // Bug 5B: Swap script avoids non-interactive `timeout` failure, matches exact CSV PID, retries move, and syncs sha256.
    [Fact]
    public void Bug5B_BuildSwapScript_AvoidsTimeoutBusyLoopAndUpdatesShaFile()
    {
        string script = AppUpdateService.BuildSwapScript(
            pid: 4242,
            stagedPath: @"C:\Users\chris\bin\ScreenShield\ScreenShield.exe.new",
            exePath: @"C:\Users\chris\bin\ScreenShield\ScreenShield.exe",
            newSha256Hex: "ABCDEF0123456789");

        Assert.DoesNotContain("timeout /t", script, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("ping 127.0.0.1 -n 2", script, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("/FO CSV", script, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("\",\"\"4242\"\",\"", script);
        Assert.Contains("if !tries! LSS 10", script);
        Assert.Contains("sha256", script);
        Assert.Contains("ABCDEF0123456789", script);
    }

    private sealed class FakeStartupService(bool initiallyEnabled) : IStartupRegistrationService
    {
        public bool Enabled { get; private set; } = initiallyEnabled;
        public bool IsEnabled() => Enabled;
        public bool SetEnabled(bool enable, string? executablePath = null)
        {
            Enabled = enable;
            return true;
        }
    }
}
