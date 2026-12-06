use crate::transcription::test_support::{BurstRecognizer, Imported, imported, run};
use serde_json::Value;

/// Checks the following JSON Schema keywords in export documents: type, required,
/// additionalProperties, properties, items, minItems, const, enum, minimum,
/// and maximum.
pub(crate) fn validate(schema: &Value, value: &Value, path: &str) {
    if let Some(expected) = schema.get("const") {
        assert_eq!(value, expected, "{path}");
    }
    if let Some(allowed) = schema.get("enum").and_then(Value::as_array) {
        assert!(
            allowed.contains(value),
            "{path}: {value} not in {allowed:?}"
        );
    }
    match schema.get("type").and_then(Value::as_str) {
        Some("object") => {
            let object = value
                .as_object()
                .unwrap_or_else(|| panic!("{path} is not an object"));
            for required in schema["required"].as_array().into_iter().flatten() {
                let key = required.as_str().unwrap();
                assert!(object.contains_key(key), "{path} lacks {key}");
            }
            let properties = schema.get("properties").and_then(Value::as_object);
            if schema.get("additionalProperties") == Some(&Value::Bool(false)) {
                for key in object.keys() {
                    assert!(
                        properties.is_some_and(|properties| properties.contains_key(key)),
                        "{path} has undeclared {key}"
                    );
                }
            }
            for (key, child) in properties.into_iter().flatten() {
                if let Some(item) = object.get(key) {
                    validate(child, item, &format!("{path}.{key}"));
                }
            }
        }
        Some("array") => {
            let items = value
                .as_array()
                .unwrap_or_else(|| panic!("{path} is not an array"));
            if let Some(minimum) = schema.get("minItems").and_then(Value::as_u64) {
                assert!(items.len() as u64 >= minimum, "{path} has too few items");
            }
            for (index, item) in items.iter().enumerate() {
                validate(&schema["items"], item, &format!("{path}[{index}]"));
            }
        }
        Some("integer") => {
            let number = value
                .as_i64()
                .unwrap_or_else(|| panic!("{path} is not an integer"));
            if let Some(minimum) = schema.get("minimum").and_then(Value::as_i64) {
                assert!(number >= minimum, "{path} below minimum");
            }
            if let Some(maximum) = schema.get("maximum").and_then(Value::as_i64) {
                assert!(number <= maximum, "{path} above maximum");
            }
        }
        Some("string") => assert!(value.is_string(), "{path} is not a string"),
        Some("boolean") => assert!(value.is_boolean(), "{path} is not a boolean"),
        _ => {}
    }
}

pub(crate) fn transcribed(seconds: u64, model: &str) -> (Imported, String) {
    let mut imported = imported(seconds);
    let outcome = run(&mut imported, &mut BurstRecognizer::new(model)).unwrap();
    (imported, outcome.revision_id)
}
