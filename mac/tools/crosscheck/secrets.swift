import Foundation

var out: [String] = []
out.append("prefix|stream|\(Secrets.targetPrefix)")
out.append("prefix|vision|\(Secrets.visionPrefix)")
for station in ["", "Blindside Radio", "Tony's Tunes", "  spaced  "] {
    out.append("target|\(station)|\(Secrets.target(for: station))")
    out.append("target-vision|\(station)|"
             + Secrets.target(for: station, prefix: Secrets.visionPrefix))
}
// Python's %r on a str: single quotes, and that is all these cases need.
func repr(_ s: String) -> String { "'\(s)'" }
for key in ["", "   ", "a", "abcd", "abcde", "  padded-key  ",
            "xxxx-yyyy-zzzz-wwww", "1234"] {
    out.append("redact|\(repr(key))|\(Secrets.redact(key))")
}
out.append("redact|None|\(Secrets.redact(""))")
let addresses = ["", "   ", "rtmps://a.rtmps.youtube.com/live2",
                 "RTMPS://A.RTMPS.YouTube.com/live2/", "rtmp://h.example/App",
                 "rtmps://b.rtmps.youtube.com:443/live2?backup=1#frag",
                 "rtmp://h.example/app?", "Live.Example.com/App/", "rtmp:/x",
                 "rtmp://", "http://H.example//", "x://y.z/a/b/"]
for address in addresses {
    out.append("host-key|\(repr(address))|\(Secrets.hostKey(address))")
}
for one in addresses {
    for other in addresses {
        out.append("same-host|\(repr(one))|\(repr(other))|"
                 + (Secrets.sameHost(one, other) ? "True" : "False"))
    }
}
print(out.joined(separator: "\n"))
