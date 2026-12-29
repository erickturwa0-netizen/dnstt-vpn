//! Transactional host route and DNS policy for ETUZA desktop TUN devices.
//!
//! The lease installs explicit resolver bypass routes before adding split
//! default routes through the TUN. It records inverse commands and replays them
//! in reverse order on stop or Drop. It does not replace the system's original
//! default route.

use std::{
    net::{IpAddr, SocketAddr, ToSocketAddrs},
    process::{Command, Output},
};

#[derive(Debug, Clone)]
pub struct RouteConfig {
    pub interface_name: String,
    /// DNS resolver as IP, IP:port, udp://IP:port or a DNS hostname:port.
    pub dns_resolver: String,
}

pub struct RouteLease {
    cleanup: Vec<CommandSpec>,
    active: bool,
}

#[derive(Debug, Clone)]
struct CommandSpec {
    program: String,
    args: Vec<String>,
}

impl CommandSpec {
    fn run(&self) -> Result<Output, String> {
        Command::new(&self.program)
            .args(&self.args)
            .output()
            .map_err(|error| format!("Could not run {}: {error}", self.program))
    }
}

impl RouteLease {
    fn new() -> Self {
        Self { cleanup: Vec::new(), active: true }
    }

    fn apply(
        &mut self,
        program: &str,
        args: &[String],
        rollback_program: &str,
        rollback_args: &[String],
    ) -> Result<(), String> {
        let spec = CommandSpec { program: program.to_owned(), args: args.to_vec() };
        let output = spec.run()?;
        if !output.status.success() {
            return Err(format!(
                "{} {} failed: {}",
                program,
                args.join(" "),
                String::from_utf8_lossy(&output.stderr).trim()
            ));
        }
        self.cleanup.push(CommandSpec {
            program: rollback_program.to_owned(),
            args: rollback_args.to_vec(),
        });
        Ok(())
    }

    fn add_cleanup(&mut self, program: &str, args: &[String]) {
        self.cleanup.push(CommandSpec { program: program.to_owned(), args: args.to_vec() });
    }

    pub fn install(config: RouteConfig) -> Result<Self, String> {
        if config.interface_name.trim().is_empty() {
            return Err("TUN interface name is empty.".to_owned());
        }
        let resolvers = parse_resolver_ips(&config.dns_resolver)?;
        #[cfg(target_os = "linux")]
        { return linux::install(config, resolvers); }
        #[cfg(target_os = "macos")]
        { return macos::install(config, resolvers); }
        #[cfg(target_os = "windows")]
        { return windows::install(config, resolvers); }
        #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
        {
            let _ = (config, resolvers);
            Err("ETUZA route manager is not supported on this operating system.".to_owned())
        }
    }

    /// Undo every route and DNS change in reverse order.
    pub fn stop(mut self) -> Result<(), String> {
        self.rollback()
    }

    fn rollback(&mut self) -> Result<(), String> {
        if !self.active { return Ok(()); }
        self.active = false;
        let mut failures = Vec::new();
        for step in self.cleanup.drain(..).rev() {
            match step.run() {
                Ok(output) if output.status.success() => {}
                Ok(output) => failures.push(format!(
                    "{} {}: {}",
                    step.program,
                    step.args.join(" "),
                    String::from_utf8_lossy(&output.stderr).trim()
                )),
                Err(error) => failures.push(error),
            }
        }
        if failures.is_empty() { Ok(()) } else {
            Err(format!("Some ETUZA route cleanup actions failed: {}", failures.join("; ")))
        }
    }
}

impl Drop for RouteLease {
    fn drop(&mut self) {
        let _ = self.rollback();
    }
}

pub fn parse_resolver_ips(raw: &str) -> Result<Vec<IpAddr>, String> {
    let mut value = raw.trim();
    if value.to_ascii_lowercase().starts_with("udp://") {
        value = &value[6..];
    }
    if value.is_empty() {
        return Err("DNS resolver is empty.".to_owned());
    }

    let host = if let Ok(socket) = value.parse::<SocketAddr>() {
        socket.ip().to_string()
    } else if let Ok(ip) = value.parse::<IpAddr>() {
        return Ok(vec![ip]);
    } else if value.starts_with('[') {
        let end = value.find(']').ok_or_else(|| "DNS IPv6 resolver is malformed.".to_owned())?;
        value[1..end].to_owned()
    } else if let Some((host, port)) = value.rsplit_once(':') {
        if port.parse::<u16>().is_ok() { host.to_owned() } else { value.to_owned() }
    } else {
        value.to_owned()
    };

    if let Ok(ip) = host.parse::<IpAddr>() {
        return Ok(vec![ip]);
    }
    let port = if value.ends_with(":53") { 53 } else { 53 };
    let addresses = (host.as_str(), port)
        .to_socket_addrs()
        .map_err(|error| format!("Could not resolve DNS resolver {host}: {error}"))?
        .map(|address| address.ip())
        .collect::<Vec<_>>();
    let mut unique = Vec::new();
    for ip in addresses {
        if !unique.contains(&ip) { unique.push(ip); }
    }
    if unique.is_empty() {
        Err(format!("DNS resolver {host} did not resolve to an IP address."))
    } else {
        Ok(unique)
    }
}

/// Choose system DNS servers that are different from the DNS resolver used
/// by the outer DNSTT/Slipstream underlay. The underlay resolver receives a
/// host route through the physical network; normal device DNS must instead
/// match the TUN split routes and be forwarded by the packet engine over SSH.
pub fn dns_address_family(addresses: &[IpAddr]) -> &'static str {
    if !addresses.is_empty() && addresses.iter().all(IpAddr::is_ipv6) {
        "IPv6"
    } else {
        "IPv4"
    }
}

pub fn select_tunnel_dns_servers(underlay_resolvers: &[IpAddr]) -> Result<Vec<IpAddr>, String> {
    let use_ipv6 = !underlay_resolvers.is_empty()
        && underlay_resolvers.iter().all(IpAddr::is_ipv6);
    let candidate_values: &[&str] = if use_ipv6 {
        &[
            "2606:4700:4700::1111",
            "2001:4860:4860::8888",
            "2620:fe::fe",
        ]
    } else {
        &["1.1.1.1", "8.8.8.8", "9.9.9.9", "208.67.222.222"]
    };

    let selected = candidate_values
        .iter()
        .filter_map(|value| value.parse::<IpAddr>().ok())
        .filter(|candidate| !underlay_resolvers.contains(candidate))
        .take(2)
        .collect::<Vec<_>>();
    if selected.is_empty() {
        return Err("No separate system DNS resolver is available; all configured DNS addresses overlap the outer tunnel resolver.".to_owned());
    }
    Ok(selected)
}

fn run_capture(program: &str, args: &[String]) -> Result<String, String> {
    let output = Command::new(program).args(args).output()
        .map_err(|error| format!("Could not run {program}: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "{program} {} failed: {}",
            args.join(" "),
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_ipv4_and_ipv6_resolver_endpoints() {
        assert_eq!(parse_resolver_ips("8.8.8.8:53").unwrap(), vec!["8.8.8.8".parse::<IpAddr>().unwrap()]);
        assert_eq!(parse_resolver_ips("udp://[2001:4860:4860::8888]:53").unwrap(), vec!["2001:4860:4860::8888".parse::<IpAddr>().unwrap()]);
    }

    #[test]
    fn rejects_empty_resolver() {
        assert!(parse_resolver_ips(" ").is_err());
    }

    #[test]
    fn system_dns_is_separate_from_the_outer_tunnel_resolver() {
        let underlay = vec!["8.8.8.8".parse::<IpAddr>().unwrap()];
        let selected = select_tunnel_dns_servers(&underlay).unwrap();
        assert!(!selected.iter().any(|ip| underlay.contains(ip)));
        assert!(selected.contains(&"1.1.1.1".parse::<IpAddr>().unwrap()));
    }

    #[test]
    fn system_dns_chooses_alternates_when_common_resolvers_are_underlay() {
        let underlay = vec![
            "1.1.1.1".parse::<IpAddr>().unwrap(),
            "8.8.8.8".parse::<IpAddr>().unwrap(),
        ];
        let selected = select_tunnel_dns_servers(&underlay).unwrap();
        assert!(selected.iter().all(|ip| !underlay.contains(ip)));
        assert!(selected.contains(&"9.9.9.9".parse::<IpAddr>().unwrap()));
    }

    #[test]
    fn windows_dns_family_matches_selected_resolver_family() {
        assert_eq!(dns_address_family(&["1.1.1.1".parse::<IpAddr>().unwrap()]), "IPv4");
        assert_eq!(dns_address_family(&["2606:4700:4700::1111".parse::<IpAddr>().unwrap()]), "IPv6");
    }

    #[test]
    fn system_dns_preserves_ipv6_on_ipv6_only_underlay() {
        let underlay = vec!["2001:4860:4860::8888".parse::<IpAddr>().unwrap()];
        let selected = select_tunnel_dns_servers(&underlay).unwrap();
        assert!(selected.iter().all(IpAddr::is_ipv6));
        assert!(!selected.contains(&underlay[0]));
        assert!(selected.contains(&"2606:4700:4700::1111".parse::<IpAddr>().unwrap()));
    }

}

#[cfg(target_os = "linux")]
mod linux {
    use super::*;
    use serde_json::Value;
    use std::net::Ipv4Addr;

    fn ip(args: &[String]) -> Result<String, String> { run_capture("ip", args) }
    fn strings(values: &[&str]) -> Vec<String> { values.iter().map(|v| (*v).to_owned()).collect() }

    fn add_underlay_route(lease: &mut RouteLease, resolver: IpAddr) -> Result<(), String> {
        let prefix = match resolver {
            IpAddr::V4(_) => format!("{resolver}/32"),
            IpAddr::V6(_) => format!("{resolver}/128"),
        };
        let family = if resolver.is_ipv4() { "-4" } else { "-6" };
        let existing = ip(&strings(&[family, "-json", "route", "show", "to", &prefix]))?;
        let parsed: Value = serde_json::from_str(&existing).unwrap_or(Value::Null);
        if parsed.as_array().is_some_and(|entries| !entries.is_empty()) {
            // A more-specific host route already exists. Preserve it unchanged.
            return Ok(());
        }

        let route = ip(&strings(&[family, "-json", "route", "get", &resolver.to_string()]))?;
        let data: Value = serde_json::from_str(&route)
            .map_err(|error| format!("Could not parse the current route to DNS resolver {resolver}: {error}"))?;
        let entry = data.as_array().and_then(|items| items.first())
            .ok_or_else(|| format!("No underlying route exists to DNS resolver {resolver}."))?;
        let device = entry.get("dev").and_then(Value::as_str)
            .ok_or_else(|| format!("Could not identify the underlying network interface for {resolver}."))?;
        let gateway = entry.get("gateway").and_then(Value::as_str);
        let mut args = vec![family.to_owned(), "route".to_owned(), "add".to_owned(), prefix.clone()];
        if let Some(gateway) = gateway {
            args.extend(strings(&["via", gateway]));
        }
        args.extend(strings(&["dev", device]));
        lease.apply("ip", &args, "ip", &strings(&[family, "route", "del", &prefix]))
    }

    pub fn install(config: RouteConfig, resolvers: Vec<IpAddr>) -> Result<RouteLease, String> {
        let mut lease = RouteLease::new();
        for resolver in &resolvers {
            if let Err(error) = add_underlay_route(&mut lease, *resolver) {
                let _ = lease.rollback();
                return Err(error);
            }
        }

        let interface = config.interface_name;
        for (forward, inverse) in [
            (
                strings(&["address", "add", "198.18.0.1/16", "dev", &interface]),
                strings(&["address", "del", "198.18.0.1/16", "dev", &interface]),
            ),
            (
                strings(&["-6", "address", "add", "fd00:6574:757a::1/64", "dev", &interface]),
                strings(&["-6", "address", "del", "fd00:6574:757a::1/64", "dev", &interface]),
            ),
        ] {
            if let Err(error) = lease.apply("ip", &forward, "ip", &inverse) {
                let _ = lease.rollback();
                return Err(format!("Could not configure both IPv4 and IPv6 TUN addresses: {error}"));
            }
        }

        for (family, prefix) in [
            ("-4", "0.0.0.0/1"),
            ("-4", "128.0.0.0/1"),
            ("-6", "::/1"),
            ("-6", "8000::/1"),
        ] {
            if let Err(error) = lease.apply(
                "ip",
                &strings(&[family, "route", "add", prefix, "dev", &interface, "metric", "5"]),
                "ip",
                &strings(&[family, "route", "del", prefix, "dev", &interface]),
            ) {
                let _ = lease.rollback();
                return Err(format!("Could not route {prefix} through ETUZA TUN: {error}"));
            }
        }

        let dns_values = select_tunnel_dns_servers(&resolvers)?
            .iter().map(ToString::to_string).collect::<Vec<_>>();
        let mut dns_args = vec!["dns".to_owned(), interface.clone()];
        dns_args.extend(dns_values);
        if let Err(error) = lease.apply("resolvectl", &dns_args, "resolvectl", &strings(&["revert", &interface])) {
            let _ = lease.rollback(); return Err(format!("Could not configure DNS on the ETUZA TUN interface (systemd-resolved is required): {error}"));
        }
        if let Err(error) = lease.apply(
            "resolvectl",
            &strings(&["domain", &interface, "~."]),
            "resolvectl",
            &strings(&["revert", &interface]),
        ) {
            let _ = lease.rollback(); return Err(error);
        }
        // A later rollback may call revert twice; this is idempotent.
        lease.add_cleanup("resolvectl", &strings(&["revert", &interface]));
        Ok(lease)
    }
}

#[cfg(target_os = "macos")]
mod macos {
    use super::*;
    use std::net::Ipv4Addr;

    fn route(args: &[String]) -> Result<String, String> { run_capture("/sbin/route", args) }
    fn ifconfig(args: &[String]) -> Result<String, String> { run_capture("/sbin/ifconfig", args) }
    fn strings(values: &[&str]) -> Vec<String> { values.iter().map(|v| (*v).to_owned()).collect() }

    fn parse_value(output: &str, key: &str) -> Option<String> {
        output.lines().find_map(|line| {
            let mut parts = line.split_whitespace();
            if parts.next()? == key { parts.next().map(str::to_owned) } else { None }
        })
    }

    fn network_service_for_device(device: &str) -> Result<String, String> {
        let output = run_capture("/usr/sbin/networksetup", &strings(&["-listnetworkserviceorder"]))?;
        let lines = output.lines().collect::<Vec<_>>();
        for (index, line) in lines.iter().enumerate() {
            if line.contains(&format!("Device: {device}")) && index > 0 {
                let name = lines[index - 1].trim();
                let name = name.trim_start_matches(|ch: char| ch == '(' || ch.is_ascii_digit() || ch == ')').trim();
                if !name.is_empty() && name != "*" { return Ok(name.to_owned()); }
            }
        }
        Err(format!("Could not map macOS interface {device} to a Network Service for DNS setup."))
    }

    pub fn install(config: RouteConfig, resolvers: Vec<IpAddr>) -> Result<RouteLease, String> {
        let mut lease = RouteLease::new();
        let interface = config.interface_name;

        let default_route = route(&strings(&["-n", "get", "default"]))?;
        let gateway = parse_value(&default_route, "gateway")
            .ok_or_else(|| "Could not identify the active macOS default gateway.".to_owned())?;
        let device = parse_value(&default_route, "interface")
            .ok_or_else(|| "Could not identify the active macOS network interface.".to_owned())?;

        for resolver in &resolvers {
            let resolver_route = route(&strings(&["-n", "get", &resolver.to_string()]))?;
            let resolver_gateway = parse_value(&resolver_route, "gateway");
            let resolver_interface = parse_value(&resolver_route, "interface").unwrap_or_else(|| device.clone());
            let prefix = if resolver.is_ipv4() { "-inet" } else { "-inet6" };
            let mut add_args = strings(&[prefix, "-n", "add", "-host", &resolver.to_string()]);
            if let Some(gateway) = resolver_gateway.as_deref() {
                add_args.push(gateway.to_owned());
            } else {
                add_args.extend(strings(&["-interface", &resolver_interface]));
            }
            if let Err(error) = lease.apply(
                "/sbin/route",
                &add_args,
                "/sbin/route",
                &strings(&[prefix, "-n", "delete", "-host", &resolver.to_string()]),
            ) {
                let _ = lease.rollback(); return Err(error);
            }
        }

        if let Err(error) = lease.apply(
            "/sbin/ifconfig",
            &strings(&[&interface, "inet", "198.18.0.1", "198.18.0.2", "netmask", "255.255.0.0", "up"]),
            "/sbin/ifconfig",
            &strings(&[&interface, "inet", "delete"]),
        ) {
            let _ = lease.rollback(); return Err(error);
        }
        if let Err(error) = lease.apply(
            "/sbin/ifconfig",
            &strings(&[&interface, "inet6", "fd00:6574:757a::1", "prefixlen", "64", "up"]),
            "/sbin/ifconfig",
            &strings(&[&interface, "inet6", "delete"]),
        ) {
            let _ = lease.rollback();
            return Err(format!("Could not configure the macOS IPv6 TUN address: {error}"));
        }

        let service = match network_service_for_device(&device) {
            Ok(value) => value,
            Err(error) => { let _ = lease.rollback(); return Err(error); }
        };
        let original_dns = run_capture("/usr/sbin/networksetup", &strings(&["-getdnsservers", &service]))?;
        let dns_values = select_tunnel_dns_servers(&resolvers)?
            .iter().map(ToString::to_string).collect::<Vec<_>>();
        let mut set_dns = vec!["-setdnsservers".to_owned(), service.clone()];
        set_dns.extend(dns_values);
        let restore_dns = if original_dns.to_ascii_lowercase().contains("there aren't any dns servers") {
            strings(&["-setdnsservers", &service, "Empty"])
        } else {
            let values = original_dns.split_whitespace().map(str::to_owned).collect::<Vec<_>>();
            let mut args = vec!["-setdnsservers".to_owned(), service.clone()];
            args.extend(values);
            args
        };
        if let Err(error) = lease.apply("/usr/sbin/networksetup", &set_dns, "/usr/sbin/networksetup", &restore_dns) {
            let _ = lease.rollback(); return Err(error);
        }

        for prefix in ["0.0.0.0/1", "128.0.0.0/1"] {
            if let Err(error) = lease.apply(
                "/sbin/route",
                &strings(&["-n", "add", "-net", prefix, "-interface", &interface]),
                "/sbin/route",
                &strings(&["-n", "delete", "-net", prefix]),
            ) {
                let _ = lease.rollback(); return Err(error);
            }
        }
        for prefix in ["::/1", "8000::/1"] {
            if let Err(error) = lease.apply(
                "/sbin/route",
                &strings(&["-inet6", "-n", "add", "-net", prefix, "-interface", &interface]),
                "/sbin/route",
                &strings(&["-inet6", "-n", "delete", "-net", prefix]),
            ) {
                let _ = lease.rollback(); return Err(error);
            }
        }
        Ok(lease)
    }
}

#[cfg(target_os = "windows")]
mod windows {
    use super::*;

    fn ps_args(script: &str) -> Vec<String> {
        vec![
            "-NoProfile".to_owned(),
            "-NonInteractive".to_owned(),
            "-ExecutionPolicy".to_owned(),
            "Bypass".to_owned(),
            "-Command".to_owned(),
            script.to_owned(),
        ]
    }

    fn ps(script: &str) -> Result<String, String> {
        run_capture("powershell.exe", &ps_args(script))
    }

    pub fn install(config: RouteConfig, resolvers: Vec<IpAddr>) -> Result<RouteLease, String> {
        let mut lease = RouteLease::new();
        let index = config.interface_name.parse::<u32>()
            .map_err(|_| "Windows TUN interface index must be numeric.".to_owned())?;
        let dns_values = select_tunnel_dns_servers(&resolvers)?;
        let dns_family = dns_address_family(&dns_values);
        let dns_list = dns_values.iter().map(|ip| format!("'{}'", ip)).collect::<Vec<_>>().join(",");

        for (family, prefix) in [("IPv4", "0.0.0.0/0"), ("IPv6", "::/0")] {
            let script = format!(
                "$r = Get-NetRoute -AddressFamily {family} -DestinationPrefix '{prefix}' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1; if ($null -eq $r) {{ throw 'No underlying default route for {family}.' }}; Write-Output ($r.NextHop.ToString() + '|' + $r.InterfaceIndex.ToString())"
            );
            let result = ps(&script)?;
            let (gateway, underlay_index) = result.trim().split_once('|')
                .ok_or_else(|| format!("Could not read the underlying {family} default route."))?;
            for resolver in resolvers.iter().filter(|ip| if family == "IPv4" { ip.is_ipv4() } else { ip.is_ipv6() }) {
                let route_prefix = if resolver.is_ipv4() { format!("{resolver}/32") } else { format!("{resolver}/128") };
                let add = format!(
                    "New-NetRoute -DestinationPrefix '{}' -InterfaceIndex {} -NextHop '{}' -RouteMetric 1 -PolicyStore ActiveStore -ErrorAction Stop",
                    route_prefix, underlay_index, gateway
                );
                let remove = format!(
                    "Get-NetRoute -DestinationPrefix '{}' -InterfaceIndex {} -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue",
                    route_prefix, underlay_index
                );
                if let Err(error) = ps(&add) {
                    // A pre-existing exact resolver route is safe to preserve.
                    let existing = ps(&format!("Get-NetRoute -DestinationPrefix '{}' -ErrorAction SilentlyContinue | Select-Object -First 1", route_prefix));
                    if existing.as_ref().map(|v| v.trim().is_empty()).unwrap_or(true) {
                        let _ = lease.rollback(); return Err(error);
                    }
                } else {
                    lease.add_cleanup("powershell.exe", &[
                        "-NoProfile".into(), "-NonInteractive".into(), "-ExecutionPolicy".into(), "Bypass".into(),
                        "-Command".into(), remove,
                    ]);
                }
            }
        }

        for (address, prefix) in [("198.18.0.1", 16u8), ("fd00:6574:757a::1", 64u8)] {
            let add = format!("New-NetIPAddress -InterfaceIndex {index} -IPAddress '{address}' -PrefixLength {prefix} -SkipAsSource $true -ErrorAction Stop");
            let del = format!("Get-NetIPAddress -InterfaceIndex {index} -IPAddress '{address}' -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue");
            if let Err(error) = ps(&add) {
                let _ = lease.rollback();
                return Err(format!("Could not configure Windows TUN address {address}: {error}"));
            }
            lease.add_cleanup("powershell.exe", &["-NoProfile".into(), "-NonInteractive".into(), "-ExecutionPolicy".into(), "Bypass".into(), "-Command".into(), del]);
        }

        let original_dns = ps(&format!(
            "$v4 = (Get-DnsClientServerAddress -InterfaceIndex {index} -AddressFamily IPv4 -ErrorAction Stop).ServerAddresses -join ','; $v6 = (Get-DnsClientServerAddress -InterfaceIndex {index} -AddressFamily IPv6 -ErrorAction Stop).ServerAddresses -join ','; Write-Output ($v4 + '|' + $v6)"
        ))?;
        let (original_v4, original_v6) = original_dns.trim().split_once('|')
            .ok_or_else(|| "Could not snapshot the original Windows IPv4/IPv6 DNS server settings.".to_owned())?;
        let safe_dns_array = |value: &str| -> String {
            value.split(',')
                .map(str::trim)
                .filter(|item| !item.is_empty())
                .map(|item| format!("'{}'", item.replace("'", "''")))
                .collect::<Vec<_>>()
                .join(",")
        };
        let old_v4 = safe_dns_array(original_v4);
        let old_v6 = safe_dns_array(original_v6);
        let restore_dns = format!(
            "$old4 = @({old_v4}); if ($old4.Count -gt 0) {{ Set-DnsClientServerAddress -InterfaceIndex {index} -AddressFamily IPv4 -ServerAddresses $old4 -ErrorAction Stop }} else {{ Set-DnsClientServerAddress -InterfaceIndex {index} -AddressFamily IPv4 -ResetServerAddresses -ErrorAction Stop }}; $old6 = @({old_v6}); if ($old6.Count -gt 0) {{ Set-DnsClientServerAddress -InterfaceIndex {index} -AddressFamily IPv6 -ServerAddresses $old6 -ErrorAction Stop }} else {{ Set-DnsClientServerAddress -InterfaceIndex {index} -AddressFamily IPv6 -ResetServerAddresses -ErrorAction Stop }}"
        );
        let dns_set = format!("Set-DnsClientServerAddress -InterfaceIndex {index} -AddressFamily {dns_family} -ServerAddresses @({dns_list}) -ErrorAction Stop");
        if let Err(error) = lease.apply(
            "powershell.exe",
            &ps_args(&dns_set),
            "powershell.exe",
            &ps_args(&restore_dns),
        ) {
            let _ = lease.rollback();
            return Err(format!("Could not set Windows tunnel DNS servers: {error}"));
        }

        for (prefix, next_hop, family) in [
            ("0.0.0.0/1", "0.0.0.0", "IPv4"),
            ("128.0.0.0/1", "0.0.0.0", "IPv4"),
            ("::/1", "::", "IPv6"),
            ("8000::/1", "::", "IPv6"),
        ] {
            let add = format!("New-NetRoute -DestinationPrefix '{prefix}' -InterfaceIndex {index} -NextHop '{next_hop}' -RouteMetric 1 -PolicyStore ActiveStore -ErrorAction Stop");
            let del = format!("Get-NetRoute -DestinationPrefix '{prefix}' -InterfaceIndex {index} -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue");
            if let Err(error) = ps(&add) {
                let _ = lease.rollback();
                return Err(format!("Could not route {family} {prefix} through ETUZA TUN: {error}"));
            }
            lease.add_cleanup("powershell.exe", &["-NoProfile".into(), "-NonInteractive".into(), "-ExecutionPolicy".into(), "Bypass".into(), "-Command".into(), del]);
        }
        Ok(lease)
    }
}
