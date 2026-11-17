/// The sentence a product surface shows while no signed release exists.
pub const NO_PUBLIC_RELEASE: &str = "No public release is available.";

/// Words a public surface may show for a capability maturity.
/// `Available` is reserved for a signed release that proved the capability.
/// Every other value stays visibly excluded.
#[must_use]
pub fn public_capability_label(maturity: &str) -> &'static str {
    match maturity {
        "Available" => "Available",
        "Fixture" => "Development fixture — not available to users",
        _ => "Unavailable",
    }
}

/// A manifest row with the two fields required for public display.
/// Runtime consumers additionally require a string identifier.
#[derive(Debug, PartialEq, Eq)]
pub struct CapabilityRow {
    pub id: Option<String>,
    pub terminology: String,
    pub maturity: String,
}

impl CapabilityRow {
    #[must_use]
    pub fn public_label(&self) -> &'static str {
        public_capability_label(&self.maturity)
    }
}

#[must_use]
pub fn capability_rows_from_json(json: &str) -> Vec<CapabilityRow> {
    let Ok(manifest) = serde_json::from_str::<serde_json::Value>(json) else {
        return Vec::new();
    };
    let Some(capabilities) = manifest["capabilities"].as_array() else {
        return Vec::new();
    };
    capabilities
        .iter()
        .filter_map(|entry| {
            Some(CapabilityRow {
                id: entry["id"].as_str().map(str::to_owned),
                terminology: entry["terminology"].as_str()?.to_owned(),
                maturity: entry["maturity"].as_str()?.to_owned(),
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::{capability_rows_from_json, public_capability_label};

    #[test]
    fn malformed_rows_do_not_hide_the_remaining_displayable_capabilities() {
        let rows = capability_rows_from_json(
            r#"{"capabilities":[
            {"maturity":"Available"},
            {"id":false,"terminology":"First","maturity":"Future"},
            {"id":"second","terminology":"Second","maturity":"Fixture"}
        ]}"#,
        );
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].id, None);
        assert_eq!(rows[0].terminology, "First");
        assert_eq!(rows[0].public_label(), "Unavailable");
        assert_eq!(rows[1].id.as_deref(), Some("second"));
        assert!(capability_rows_from_json("invalid").is_empty());
    }

    #[test]
    fn unproved_maturities_stay_excluded() {
        assert_eq!(public_capability_label("Available"), "Available");
        assert_eq!(
            public_capability_label("Fixture"),
            "Development fixture — not available to users"
        );
        assert_eq!(public_capability_label("Unavailable"), "Unavailable");
        assert_eq!(public_capability_label("anything-else"), "Unavailable");
    }
}
