# PowerGuard

A small Windows tray app that warns you when the electricity goes out and your PC is running on the IPS. If nobody responds within 3 minutes, it hibernates the PC. Hibernating saves all open windows to disk, and they come back when you turn the PC on again.

## Setup (one time)

1. Copy this folder somewhere permanent, for example `C:\PowerGuard`.
2. Double-click **Enable-Hibernate.bat** and accept the admin prompt. Windows often has hibernation turned off.
3. Double-click **Start-PowerGuard.bat**. A settings window opens the first time. Choose your options, then press **Save**.
4. Right-click the tray icon and choose **Test alert** to see and hear the warning. The test never hibernates the PC.

The tray icon is green when mains power is on, red when the PC is running on the IPS, and grey when power status is unknown or the app needs setting up.

## How it detects a power cut

A desktop PC can't measure mains voltage, because the IPS output looks the same to the power supply. PowerGuard uses one of these instead:

| Your setup | What to do |
|---|---|
| Laptop, or an IPS/UPS with a **USB cable** connected to the PC | Nothing. Windows reports "on battery" directly and **Auto** mode uses it. |
| Desktop with an ordinary IPS (no USB) | Pick a network device that is plugged **straight into the wall, not into the IPS**, such as the Wi-Fi router, a cheap Wi-Fi smart plug, or a TV box. Enter its IP address in Settings and press **Test**. When the power goes out, that device stops responding and PowerGuard raises the alarm. |

Tips for the ping method:
- Give the device a fixed IP address (DHCP reservation in your router) so the address doesn't change.
- If your router runs on the IPS, it keeps working during a power cut. In that case you need a *different* device on mains, and a cheap smart plug works well.
- If someone switches that device off, you'll get a false alarm. Just press **I'm here**.

## The alert

- A large, flashing, always-on-top red window shows a countdown, with an alarm sound every 5 seconds.
- **Hibernate now** hibernates the PC immediately.
- **I'm here – don't hibernate** cancels the automatic hibernate for this outage. The tray icon stays red.
- If the electricity comes back during the countdown, the alert closes by itself.

If hibernation fails, for example because it's still disabled, PowerGuard shuts the PC down normally instead.

Settings are saved in `PowerGuard.config.json`. Events are logged in `PowerGuard.log`, which you can open from the tray menu.
