use watchwall_protocol::HealthResponse;

/// Build the hub's current health response using the crate version.
pub fn health_response() -> HealthResponse {
    HealthResponse::ok(env!("CARGO_PKG_VERSION"))
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let health = health_response();
    if args.iter().any(|arg| arg == "--version" || arg == "-V") {
        println!(
            "watchwall-hub {} (protocol v{})",
            health.version, health.protocol_version
        );
        return;
    }

    println!(
        "watchwall-hub {} initialized (protocol v{}, status={}). Server runtime arrives in Issue #2.",
        health.version, health.protocol_version, health.status
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use watchwall_protocol::PROTOCOL_VERSION;

    #[test]
    fn hub_health_response_matches_crate_and_protocol() {
        let health = health_response();
        assert_eq!(health.status, "ok");
        assert_eq!(health.version, env!("CARGO_PKG_VERSION"));
        assert_eq!(health.protocol_version, PROTOCOL_VERSION);
    }
}
