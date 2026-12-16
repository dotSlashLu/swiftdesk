# Keyboard input and session boundaries

ScreenSwoop uses the running macOS app to post keyboard and pointer events.
Enable Screen Recording and Accessibility & input in ScreenSwoop settings.
The native build does not install a privileged helper or launch agent.

Lock-screen input depends on the permissions and capabilities of the active macOS session.
Keep a local way to unlock the Mac when testing. ScreenSwoop cannot unlock FileVault before
macOS starts or guarantee control after switching users or signing out.
