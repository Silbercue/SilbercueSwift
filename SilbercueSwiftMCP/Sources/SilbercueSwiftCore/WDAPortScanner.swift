import Darwin
import Foundation

/// Finds out which simulator the WDA runner behind a port belongs to.
/// Runners are host processes whose executable path contains the simulator UDID, so this
/// also works for runners started by another MCP server and for the original WDA.
/// Uses libproc directly (~10ms): lsof takes ~170ms and stalled for a minute under load.
public enum WDAPortScanner {
    public struct Listener: Sendable, Equatable {
        public let pid: Int32
        /// Uppercased simulator UDID, or nil if the process doesn't run inside a simulator.
        public let udid: String?
    }

    static let portRange: ClosedRange<UInt16> = 8100...8109

    /// Listening TCP sockets of the current user's processes within `portRange`.
    public static func scan() -> [UInt16: Listener] {
        var result: [UInt16: Listener] = [:]
        for pid in allPIDs() {
            for port in listeningPorts(of: pid) where portRange.contains(port) {
                result[port] = Listener(pid: pid, udid: simulatorUDID(inPath: executablePath(of: pid)))
            }
        }
        return result
    }

    /// Extracts the UDID from ".../CoreSimulator/Devices/<UDID>/data/...".
    static func simulatorUDID(inPath path: String) -> String? {
        guard let marker = path.range(of: "/CoreSimulator/Devices/") else { return nil }
        let udid = String(path[marker.upperBound...].prefix(36))
        return UUID(uuidString: udid) == nil ? nil : udid.uppercased()
    }

    // MARK: - libproc

    private static func allPIDs() -> [Int32] {
        // Headroom for processes that start between the two calls
        var pids = [Int32](repeating: 0, count: Int(max(0, proc_listallpids(nil, 0))) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.stride))
        return pids.prefix(Int(max(0, count))).filter { $0 > 0 }
    }

    private static func listeningPorts(of pid: Int32) -> [UInt16] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }  // exited, or another user's process
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, needed)
        guard used > 0 else { return [] }

        return fds.prefix(Int(used) / stride).compactMap { fd in
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return nil }
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return nil }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { return nil }
            return UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
        }
    }

    private static func executablePath(of pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)  // PROC_PIDPATHINFO_MAXSIZE
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(cString: buffer)
    }
}
