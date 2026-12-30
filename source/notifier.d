/// Desktop notifications through D-Bus, the message bus of Linux and
/// BSD desktops. Any notification service answers: KDE's and GNOME's
/// built-in ones, or mako, dunst, swaync and fnott on Niri.
module notifier;

import cdeps;
import std.string : toStringz;

/// The name of our .desktop file: notification services use it to find
/// the icon and the program's name.
enum desktopEntry = "io.github.shenri1.tatty";

struct Notifier
{
    private DBusConnection* bus;
    private bool unavailable;            // no session bus: stop trying
    private ulong[5] recent;             // when the last few were sent

    /// Sends one notification. Programs could flood the desktop, so at
    /// most 5 go out in any 10 seconds; the rest are dropped.
    bool send(string title, string body, ubyte urgency, ulong nowMs)
    {
        if (unavailable)
            return false;
        if (recent[0] != 0 && nowMs - recent[0] < 10_000)
            return false;
        recent[0 .. $ - 1] = recent[1 .. $].dup;
        recent[$ - 1] = nowMs;

        if (bus is null)
        {
            bus = tatty_session_bus();   // connects the first time only
            if (bus is null)
            {
                unavailable = true;
                return false;
            }
        }
        return tatty_notify(bus, "tatty", desktopEntry, (title.length ? title : "tatty").toStringz,
                            body.toStringz, urgency) != 0;
    }
}
