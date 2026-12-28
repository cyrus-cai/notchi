// Checks for the Join button's link rules (`MeetingLink`). Not part of the app
// target:
//
//   swiftc -swift-version 5 scripts/meeting_link_eval/main.swift \
//       NotchGlass/Sources/MeetingLink.swift -o /tmp/meeting_link_eval && /tmp/meeting_link_eval

import Foundation

var bad = 0
func expect(_ want: String?, _ what: String, url: String? = nil, at location: String? = nil, notes: String? = nil) {
    let got = MeetingLink.find(url: url.flatMap(URL.init(string:)), location: location, notes: notes)?.absoluteString
    print(got == want ? "ok    \(what)" : "FAIL  \(what): got \(got ?? "none")")
    if got != want { bad += 1 }
}

// Invitations as each service writes them.
expect("https://us02web.zoom.us/j/81234567890?pwd=aBcD1234.1", "Zoom", notes: """
Amy is inviting you to a scheduled Zoom meeting.
Join Zoom Meeting
https://us02web.zoom.us/j/81234567890?pwd=aBcD1234.1

Meeting ID: 812 3456 7890
Passcode: 123456
Find your local number: https://us02web.zoom.us/u/kbc3xyz
""")
expect("https://meet.google.com/abc-defg-hij", "Google Meet", notes: """
-::~:~::~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~::~:~::-
Join with Google Meet: https://meet.google.com/abc-defg-hij
Or dial: (US) +1 555-000-0000 PIN: 123456789#
More phone numbers: https://tel.meet/abc-defg-hij?pin=123456789
Learn more about Meet at: https://support.google.com/a/users/answer/9282720
""")
let teams = "https://teams.microsoft.com/l/meetup-join/19%3ameeting_NzQ0Zjg%40thread.v2/0?context=%7b%22Tid%22%3a%22aa%22%7d"
expect(teams, "Teams", notes: """
Microsoft Teams Need help?<https://aka.ms/JoinTeamsMeeting?omkt=en-US>
Join the meeting now<\(teams)>
Meeting options<https://teams.microsoft.com/meetingOptions/?organizerId=1&tenantId=2>
""")
expect("https://teams.microsoft.com/meet/2345678901234?p=AbCd", "Teams, short link", at: "https://teams.microsoft.com/meet/2345678901234?p=AbCd")
expect("https://acme.webex.com/acme/j.php?MTID=m0123456789abcdef", "Webex", notes: """
<a href="https://acme.webex.com/acme/j.php?MTID=m0123456789abcdef">Join meeting</a>
Need help? Go to https://help.webex.com
""")
expect("https://acme.webex.com/meet/amy", "Webex, personal room", at: "https://acme.webex.com/meet/amy")
expect("https://vc.feishu.cn/j/123456789", "Feishu", notes: "会议链接：https://vc.feishu.cn/j/123456789。会议号：123 456 789")
expect("https://vc.larksuite.com/j/123456789", "Lark", notes: "Join: https://vc.larksuite.com/j/123456789")
expect("https://meeting.tencent.com/dm/aBcDeF123456", "Tencent Meeting", notes: """
王五 邀请您参加腾讯会议
点击链接直接加入会议：
https://meeting.tencent.com/dm/aBcDeF123456，会议号：123-456-789
""")

// Where the link is.
expect("https://meet.google.com/aaa-bbbb-ccc", "the event's own link wins over the notes",
       url: "https://meet.google.com/aaa-bbbb-ccc", notes: "old: https://zoom.us/j/1112223334")
expect("https://zoom.us/j/1112223334", "a link field that is no meeting is passed over",
       url: "https://calendar.example.com/e/1", notes: "https://zoom.us/j/1112223334")
expect(nil, "a repeating meeting with an old link in the notes",
       at: "https://zoom.us/j/9998887776", notes: "Last month: https://zoom.us/j/1112223334")
expect(nil, "two services", notes: "https://zoom.us/j/9998887776 or https://meet.google.com/abc-defg-hij")
expect("https://us02web.zoom.us/j/9998887776?pwd=x", "one meeting written twice",
       at: "https://zoom.us/j/9998887776", notes: "https://us02web.zoom.us/j/9998887776?pwd=x")
expect("https://zoom.us/j/9998887776?pwd=x&uname=y", "an HTML link", notes: "<a href=\"https://zoom.us/j/9998887776?pwd=x&amp;uname=y\">")
expect(nil, "no link", at: "Room 3", notes: "Bring the figures")
expect(nil, "nothing at all")

// Not the service's page.
for (what, link) in [
    ("zoom.us as a subdomain", "https://zoom.us.evil.com/j/1112223334"),
    ("a name ending in zoom.us", "https://evilzoom.us/j/1112223334"),
    ("zoom.us as the user name", "https://zoom.us@evil.com/j/1112223334"),
    ("a real host with a user name", "https://amy@zoom.us/j/1112223334"),
    ("another port", "https://zoom.us:8443/j/1112223334"),
    ("plain http", "http://zoom.us/j/1112223334"),
    ("the app's own scheme", "zoommtg://zoom.us/join?confno=1112223334"),
    ("the service in the query", "https://evil.com/?u=https://zoom.us/j/1112223334"),
    ("a subdomain of Meet", "https://meet.google.com.evil.com/abc-defg-hij"),
    ("a look-alike letter", "https://zооm.us/j/1112223334"),
    ("Zoom's home page", "https://zoom.us/"),
    ("a Zoom recording", "https://us02web.zoom.us/rec/share/abcdef"),
    ("Meet's home page", "https://meet.google.com/"),
    ("Teams meeting options", "https://teams.microsoft.com/meetingOptions/?organizerId=1"),
    ("a Feishu document", "https://acme.feishu.cn/docx/AbCdEf"),
    ("a Tencent recording", "https://meeting.tencent.com/crm/abc123"),
    ("Webex j.php with no meeting", "https://acme.webex.com/acme/j.php"),
] {
    expect(nil, what, url: link)
    expect(nil, what + ", in the notes", notes: "Join: \(link)")
}

let start = Date()
let join = MeetingJoin(url: URL(string: "https://zoom.us/j/1112223334")!, until: start.addingTimeInterval(MeetingJoin.grace))
for (what, ok) in [("open 5 minutes after the start, less a second", join.open(at: start.addingTimeInterval(299))),
                   ("closed at 5 minutes", !join.open(at: start.addingTimeInterval(300)))] {
    print(ok ? "ok    \(what)" : "FAIL  \(what)"); if !ok { bad += 1 }
}
print(bad == 0 ? "all passed" : "\(bad) failed")
exit(bad == 0 ? 0 : 1)
