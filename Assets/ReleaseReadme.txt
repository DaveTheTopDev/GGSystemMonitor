================================================================================
                           GGSYSTEMMONITOR {VERSION}
                          Author: DaveTheTopDev
================================================================================

  Displays hardware readings and widgets on compatible SteelSeries GG OLEDs.
  This is the standalone Windows {ARCH} bundle.

================================================================================
  INSTALLATION / UPDATING
================================================================================
  1. Extract the entire ZIP. Keep Install.bat beside the GGSystemMonitor folder.
  2. Run Install.bat and approve the Windows administrator prompt.
  3. Choose installation options for a new install, or update the existing copy.
     Updates keep your settings, presets, and startup and shortcut choices.
     The same-version installer offers Repair.
  4. Setup installs missing .NET Framework 4.8 and PawnIO prerequisites from
     this bundle. SteelSeries GG must already be installed. Restart if asked.

  From 3.4.0 onward, Settings checks GitHub for newer releases. Choose Update
  to download and install a release, then expand Changelog in the success
  dialog to read the release notes. The standalone installer remains available.

================================================================================
  WHAT'S NEW IN {VERSION}
================================================================================
  - In-app updates verify the release ZIP before installing it.
  - Simple shows CPU temperature on top and GPU temperature on the bottom.
    Editing either built-in preset creates and selects a custom copy.
  - Reset General and Diagnostics leaves the Display tab and presets alone.
  - Synchronized OLED rotation pairs eligible widgets and applies priority
    and visibility changes at shared rotation boundaries.
  - Force sync line cycles is on by default. The shorter line holds its last
    widget until both lines can restart together.
  - Click a highlighted widget again to deselect it and hide its settings.

================================================================================
  FOLDER LAYOUT
================================================================================
  Install.bat
  README.txt
  GGSystemMonitor\
      GGSystemMonitor.exe, its DLLs and icon
      Install.ps1 and its setup support scripts
      README.md, LICENSE, and THIRD-PARTY-NOTICES.md
      Prerequisites\
          .NET Framework and PawnIO installers, plus driver source archives

================================================================================
  SUPPORT
================================================================================
  If setup fails, see the current stage and %TEMP%\GGSystemMonitor-install.log.
  Use the Diagnostics tab to check sensor availability and export a support report.

  https://github.com/DaveTheTopDev/GGSystemMonitor
  https://github.com/DaveTheTopDev/GGSystemMonitor/issues

  Not affiliated with or endorsed by SteelSeries.
