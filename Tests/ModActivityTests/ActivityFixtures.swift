// Text from real programs, taken on a Mac with macOS 26. Only a few rows are kept.

enum Fixtures {
    /// `nettop -P -L 2 -s 1 -J bytes_in,bytes_out -x`. Two samples. The names of the 2.1.346 rows hold dots.
    static let nettop = """
        ,bytes_in,bytes_out,
        launchd.1,0,0,
        apsd.373,1386971,5099762,
        mDNSResponder.420,15143586,3774075,
        Slack Helper.8574,451040,122364,
        2.1.346.9299,588518,1445776,
        claude.42905,129910704,2520312,
        ,bytes_in,bytes_out,
        launchd.1,0,0,
        apsd.373,1386971,5099762,
        mDNSResponder.420,15149304,3774891,
        Slack Helper.8574,451040,122364,
        2.1.346.9299,590511,1448532,
        claude.42905,129911378,2522074,
        NewProc.9999,500,500,
        """

    /// `lsof -p <pid>`
    static let lsofFiles = """
        COMMAND   PID         USER   FD   TYPE DEVICE SIZE/OFF                NODE NAME
        bash    50691 akshitanchan  cwd    DIR   1,14      256           215990135 /private/tmp/scratch dir
        bash    50691 akshitanchan  txt    REG   1,14  1290128 1152921500312571355 /bin/bash
        bash    50691 akshitanchan  txt    REG   1,14  2562000 1152921500312573255 /usr/lib/dyld
        bash    50691 akshitanchan    0r   CHR    3,2      0t0                 339 /dev/null
        bash    50691 akshitanchan    1w   REG   1,14     2097           216012838 /private/tmp/out.txt
        """

    /// `lsof -nP -iTCP -sTCP:LISTEN`. The same port shows for IPv4 and IPv6.
    static let lsofListening = """
        COMMAND     PID         USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        rapportd    677 akshitanchan   10u  IPv4 0x90fc7c04b5f65bab      0t0  TCP *:49180 (LISTEN)
        rapportd    677 akshitanchan   11u  IPv6 0x2364beebbc7ebfec      0t0  TCP *:49180 (LISTEN)
        tunnel-cl  1032 akshitanchan    6u  IPv4 0x3e68531c1588d6b5      0t0  TCP 127.0.0.1:18765 (LISTEN)
        claude    42905 akshitanchan   23u  IPv4 0x12082b45ceefc796      0t0  TCP 127.0.0.1:57042 (LISTEN)
        """

    /// `lsof -nP -i -a -p <pid>`
    static let lsofSockets = """
        COMMAND   PID         USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        claude  42905 akshitanchan   11u  IPv4 0xbd322a2370c83048      0t0  TCP 192.168.0.185:58028->160.79.104.10:443 (ESTABLISHED)
        claude  42905 akshitanchan   23u  IPv4 0x12082b45ceefc796      0t0  TCP 127.0.0.1:57042 (LISTEN)
        """

    /// `pmset -g sched`
    static let pmsetSched = """
        Scheduled power events:
         [0]  wake at 07/03/2026 09:45:00 by 'com.apple.alarm.user-invisible-com.apple.calaccessd.alarmEngine.alarm.name'
         [1]  wake at 07/03/2026 22:45:55 by 'com.apple.alarm.user-invisible-com.apple.acmd.alarm'
        """

    /// The repeating section is not from a real Mac. It follows the `pmset` man page format.
    static let pmsetRepeating = """
        Repeating power events:
          wakepoweron at 8:00AM weekdays
        Scheduled power events:
         [0]  wake at 07/03/2026 09:45:00 by 'com.apple.alarm.user-invisible-x'
        """

    /// `pmset -g assertions`
    static let pmsetAssertions = """
        2026-12-17 12:45:30 +0100
        Assertion status system-wide:
           BackgroundTask                 0
           UserIsActive                   1
           PreventUserIdleSystemSleep     1
        Listed by owning process:
           pid 8831(caffeinate): [0x000087600001999c] 49:13:02 PreventUserIdleSystemSleep named: "caffeinate command-line tool"
        \tDetails: caffeinate asserting on behalf of Process ID 8407
        \tLocalized=THE CAFFEINATE TOOL IS PREVENTING SLEEP.
           pid 8831(caffeinate): [0x000087600007999d] 49:13:02 PreventSystemSleep named: "caffeinate command-line tool"
           pid 8447(cloudd): [0x00033b7b000c8c68] 00:00:03 SystemIsActive named: "NSURLSessionTask 7DFFDB70"
        \tTimeout will fire in 10797 secs Action=TimeoutActionTurnOff
           pid 405(WindowServer): [0x00033255000982c4] 00:00:00 UserIsActive named: "com.apple.iohideventsystem.queue.tickle"
           pid 79259(Claude): [0x0003208b0001a084] 01:54:59 NoIdleSleepAssertion named: "Electron"
        No kernel assertions.
        """

    /// The start of `sample <pid> 1`.
    static let sample = """
        Analysis of sampling bash (pid 50691) every 1 millisecond
        Process:         bash [50691]
        Path:            /bin/bash

        Call graph:
            840 Thread_6412331   DispatchQueue_1: com.apple.main-thread  (serial)
              840 start  (in dyld) + 6992  [0x185c444e4]
                840 ???  (in bash)  load address 0x104dcc000 + 0x1a80  [0x104dcda80]
                  840 read  (in libsystem_kernel.dylib) + 8  [0x185f0b2a0]

        Total number in stack (recursive counted multiple, when >=5):
                5       start  (in dyld) + 6992  [0x185c444e4]

        Binary Images:
               0x104dcc000 -        0x104ec7fff  bash
        """
}
