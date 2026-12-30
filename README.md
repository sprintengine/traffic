# Traffic

A Mac app that shows how all your computers are doing: CPU, GPU, memory, temperature, fan, disks and network. Open a machine to see each app on it, what the app's traffic is for, and which of its windows or helpers are busy. Helpers and terminal commands count under the app that started them.

![Four computers, each with its CPU, GPU, memory, disks and network](docs/fleet.png)

![One Mac, with its apps on the left and charts of what it uses on the right](docs/machine.png)

To find out what fills a drive, click the drive, or choose Disk above the list. Traffic measures every folder on it, and you click your way into the large ones. A drive with 11 million files took a little over two minutes. Traffic only looks, and never deletes anything.

![A drive, with its largest folders first](docs/disk.png)

To compare two apps, click one and Command-click the other. To compare apps on two machines, pick one, open the other machine, and right-click the second. Both are drawn to the same scale.

![Two apps side by side](docs/compare.png)

The computers in these pictures are made up.

Only the Disk page needs a permission: Full Disk Access, in System Settings under Privacy & Security. The page tells you when it is missing, and you drag the app from there into the list. Each Mac needs it for its own drives.

It needs no admin rights and never reads the contents of your traffic. The byte counts come from the system's own counters. To name the far end of a connection, it asks your DNS server which name belongs to the address.

## Other machines

Open Traffic on two Macs that are on your Tailscale network, and each one shows the other. There is nothing to set up. While the app is open, it answers on port 47800 of your Tailscale network, but only to machines that are signed in to your own Tailscale account. Machines that someone shared with you, tagged servers and the public internet get no answer. What it sends is what you see in the app, which includes the names of your apps, of the sites that they talk to, and of large files and folders.

Linux machines, Windows PCs and Macs where Traffic isn't open are read over SSH instead, so each of those needs an SSH login that works without a password. The connection goes over Tailscale, which has already checked which machine it is, so Traffic accepts the machine's SSH key the first time that it sees it. A key that changes later is refused. Traffic copies a small reader to the machine, which deletes itself as soon as it runs and stops when the connection closes. Linux machines need `python3`. On a Windows PC nothing is copied: PowerShell runs the reader from memory, and it stops within about 30 seconds if the connection is cut.

The app ignores `Include` lines in your SSH settings. The included files can be on an external drive, and opening one there makes macOS show a permission pop-up.

## Build

    ./make-app.sh            # makes dist/Traffic.app
    swift test

macOS ties Full Disk Access to the signature. Set `SIGN` to the name of a signing certificate when you build, so that the permission lasts from one build to the next.

## The command line

`Traffic.app/Contents/MacOS/traffic-log` works without opening the app:

    traffic-log fleet              # the state of every machine, as one line of JSON
    traffic-log fleet --every 5    # a new line every 5 seconds, until it is stopped
    traffic-log disk ~/Downloads   # the largest things in a folder or drive
    traffic-log                    # every process on this Mac

`traffic-log --help` lists the options.

## Limits

- Encrypted connections can't be told apart for certain. A web connection that stays open and keeps passing data is listed as live, which covers WebSockets and streamed replies.
- macOS counts CPU for each process, not for each window. Browser-style apps use a process for most windows and tabs, so those can be told apart, but not by name, because the browser doesn't tell other apps which page belongs to which process. The browser's own task manager lists both, and Traffic shows the process number to look for. Their GPU use can't be split.
- On Linux without admin rights, only TCP connections of your own programs belong to an app. The machine's total covers everything.
- On Windows, traffic for each app needs an SSH login with admin rights, and covers TCP only. The machine's total covers everything.
- `traffic-log disk` runs with the permissions of your terminal, so macOS can ask about a protected folder.
- On a Mac, the temperature is the hottest sensor in the chip, and it needs an Apple chip. Apple doesn't document these sensors, so a macOS update can make the temperature and the fan disappear.
- On Windows, the temperature and the fan are those of an NVIDIA graphics card, and the fan is a percentage. Windows has no dependable way to read the processor's temperature or the case fans. Linux machines show neither.
- Only Macs can show what is on their drives.
- When copies of a file share their space on a drive, each copy is counted in full. So folders can add up to more than the drive holds.
- Totals start when you open the app.
- Packet headers aren't counted, so a network card's own count is a few percent higher.
