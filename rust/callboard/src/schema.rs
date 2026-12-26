//! The subset of JSON Schema a tool's arguments use (SPEC §6.3).
//!
//! One value is both published to the host and applied to every call, so what
//! a model is told and what it is refused for cannot drift apart.

use serde_json::{Map, Value, json};

use crate::tool::{Refusal, code};

/// The shape of a value. Objects are closed: a property the schema does not
/// name is refused.
#[derive(Debug, Clone, PartialEq)]
pub enum Schema {
    String {
        description: Option<String>,
        one_of: Option<Vec<String>>,
    },
    Integer {
        description: Option<String>,
        minimum: Option<i64>,
        maximum: Option<i64>,
    },
    Number {
        description: Option<String>,
        minimum: Option<f64>,
        maximum: Option<f64>,
    },
    Boolean {
        description: Option<String>,
    },
    Array {
        items: Box<Schema>,
        description: Option<String>,
        min_items: Option<usize>,
        max_items: Option<usize>,
    },
    Object {
        properties: Vec<(String, Schema)>,
        required: Vec<String>,
        description: Option<String>,
    },
    /// Any one of several shapes.
    OneOf {
        options: Vec<Schema>,
        description: Option<String>,
    },
    /// A JSON Schema the product already has, published as it stands. The kit
    /// checks only what it can check without interpreting it: that required
    /// properties are present and, where the schema is closed, that no other
    /// is. The rest is checked when the tool reads its arguments as a type
    /// ([`crate::Args::parse`]).
    Given {
        schema: Value,
    },
    /// An object or an array of any shape: a document the tool reads itself.
    Structure {
        description: Option<String>,
    },
    /// Any JSON value.
    Any {
        description: Option<String>,
    },
    /// A path kept inside the named root (SPEC §9.3). Published as a string;
    /// read with [`crate::Args::path`], which confines it.
    Path {
        root: String,
        description: Option<String>,
    },
}

impl Schema {
    pub fn string() -> Self {
        Schema::String {
            description: None,
            one_of: None,
        }
    }

    /// A string that must be one of `values`.
    pub fn choice(values: &[&str]) -> Self {
        Schema::String {
            description: None,
            one_of: Some(values.iter().map(|v| (*v).to_owned()).collect()),
        }
    }

    pub fn integer() -> Self {
        Schema::Integer {
            description: None,
            minimum: None,
            maximum: None,
        }
    }

    pub fn integer_in(minimum: i64, maximum: i64) -> Self {
        Schema::Integer {
            description: None,
            minimum: Some(minimum),
            maximum: Some(maximum),
        }
    }

    pub fn number() -> Self {
        Schema::Number {
            description: None,
            minimum: None,
            maximum: None,
        }
    }

    pub fn boolean() -> Self {
        Schema::Boolean { description: None }
    }

    pub fn array(items: Schema) -> Self {
        Schema::Array {
            items: Box::new(items),
            description: None,
            min_items: None,
            max_items: None,
        }
    }

    pub fn object() -> Self {
        Schema::Object {
            properties: Vec::new(),
            required: Vec::new(),
            description: None,
        }
    }

    pub fn one_of(options: Vec<Schema>) -> Self {
        Schema::OneOf {
            options,
            description: None,
        }
    }

    /// A schema generated elsewhere, for an object. Panics if it is not one.
    pub fn given(schema: Value) -> Self {
        assert!(
            schema.get("type").and_then(Value::as_str) == Some("object"),
            "a given schema describes a tool's arguments, so its type is \"object\""
        );
        Schema::Given { schema }
    }

    pub fn structure() -> Self {
        Schema::Structure { description: None }
    }

    pub fn any() -> Self {
        Schema::Any { description: None }
    }

    pub fn path(root: &str) -> Self {
        Schema::Path {
            root: root.to_owned(),
            description: None,
        }
    }

    /// The same schema with a description for the model.
    pub fn describe(mut self, text: &str) -> Self {
        let slot = match &mut self {
            Schema::String { description, .. }
            | Schema::Integer { description, .. }
            | Schema::Number { description, .. }
            | Schema::Boolean { description }
            | Schema::Array { description, .. }
            | Schema::Object { description, .. }
            | Schema::OneOf { description, .. }
            | Schema::Structure { description }
            | Schema::Any { description }
            | Schema::Path { description, .. } => description,
            Schema::Given { schema } => {
                if let Some(object) = schema.as_object_mut() {
                    object.insert("description".into(), json!(text));
                }
                return self;
            }
        };
        *slot = Some(text.to_owned());
        self
    }

    /// Adds a property that must be present. Only on an object.
    pub fn required(self, name: &str, schema: Schema) -> Self {
        self.with_property(name, schema, true)
    }

    /// Adds a property that may be absent. Only on an object.
    pub fn optional(self, name: &str, schema: Schema) -> Self {
        self.with_property(name, schema, false)
    }

    fn with_property(mut self, name: &str, schema: Schema, is_required: bool) -> Self {
        let Schema::Object {
            properties,
            required,
            ..
        } = &mut self
        else {
            panic!("properties belong on Schema::object()");
        };
        assert!(
            properties.iter().all(|(existing, _)| existing != name),
            "property \"{name}\" is declared twice"
        );
        properties.push((name.to_owned(), schema));
        if is_required {
            required.push(name.to_owned());
        }
        self
    }

    /// The property of an object schema, if this is one and has it.
    pub(crate) fn property(&self, name: &str) -> Option<&Schema> {
        match self {
            Schema::Object { properties, .. } => properties
                .iter()
                .find(|(key, _)| key == name)
                .map(|(_, schema)| schema),
            _ => None,
        }
    }

    /// As published to a host: no boolean sub-schemas, no dialect marker, no
    /// annotation-only keywords, so the strictest host accepts it.
    pub fn to_json(&self) -> Value {
        let mut out = Map::new();
        let describe = |out: &mut Map<String, Value>, description: &Option<String>| {
            if let Some(text) = description {
                out.insert("description".into(), json!(text));
            }
        };
        match self {
            Schema::String {
                description,
                one_of,
            } => {
                out.insert("type".into(), json!("string"));
                describe(&mut out, description);
                if let Some(values) = one_of {
                    out.insert("enum".into(), json!(values));
                }
            }
            Schema::Path { description, .. } => {
                out.insert("type".into(), json!("string"));
                describe(&mut out, description);
            }
            Schema::Integer {
                description,
                minimum,
                maximum,
            } => {
                out.insert("type".into(), json!("integer"));
                describe(&mut out, description);
                if let Some(minimum) = minimum {
                    out.insert("minimum".into(), json!(minimum));
                }
                if let Some(maximum) = maximum {
                    out.insert("maximum".into(), json!(maximum));
                }
            }
            Schema::Number {
                description,
                minimum,
                maximum,
            } => {
                out.insert("type".into(), json!("number"));
                describe(&mut out, description);
                if let Some(minimum) = minimum {
                    out.insert("minimum".into(), json!(minimum));
                }
                if let Some(maximum) = maximum {
                    out.insert("maximum".into(), json!(maximum));
                }
            }
            Schema::Boolean { description } => {
                out.insert("type".into(), json!("boolean"));
                describe(&mut out, description);
            }
            Schema::Array {
                items,
                description,
                min_items,
                max_items,
            } => {
                out.insert("type".into(), json!("array"));
                describe(&mut out, description);
                out.insert("items".into(), items.to_json());
                if let Some(min_items) = min_items {
                    out.insert("minItems".into(), json!(min_items));
                }
                if let Some(max_items) = max_items {
                    out.insert("maxItems".into(), json!(max_items));
                }
            }
            Schema::Object {
                properties,
                required,
                description,
            } => {
                out.insert("type".into(), json!("object"));
                describe(&mut out, description);
                let mut published = Map::new();
                for (name, schema) in properties {
                    published.insert(name.clone(), schema.to_json());
                }
                out.insert("properties".into(), Value::Object(published));
                if !required.is_empty() {
                    out.insert("required".into(), json!(required));
                }
                out.insert("additionalProperties".into(), json!(false));
            }
            Schema::OneOf {
                options,
                description,
            } => {
                describe(&mut out, description);
                out.insert(
                    "oneOf".into(),
                    Value::Array(options.iter().map(Schema::to_json).collect()),
                );
            }
            Schema::Given { schema } => {
                // The dialect marker is the one key strict hosts are known to
                // refuse; the rest is the product's and goes out untouched.
                let mut published = schema.as_object().cloned().unwrap_or_default();
                published.remove("$schema");
                return Value::Object(published);
            }
            Schema::Structure { description } => {
                out.insert("type".into(), json!(["object", "array"]));
                describe(&mut out, description);
            }
            Schema::Any { description } => describe(&mut out, description),
        }
        Value::Object(out)
    }

    /// Checks a value. The first problem is a refusal naming where it is.
    pub fn validate(&self, value: &Value, at: &str) -> Result<(), Refusal> {
        let fail =
            |message: String| Refusal::new(code::INVALID_ARGUMENTS, &format!("{at}: {message}"));
        match self {
            Schema::String { one_of, .. } => {
                let Some(text) = value.as_str() else {
                    return Err(fail("expected a string".into()));
                };
                if let Some(values) = one_of
                    && !values.iter().any(|allowed| allowed == text)
                {
                    return Err(fail(format!("expected one of {}", values.join(", "))));
                }
            }
            Schema::Path { .. } => {
                if !value.is_string() {
                    return Err(fail("expected a path as a string".into()));
                }
            }
            Schema::Integer {
                minimum, maximum, ..
            } => {
                // Exact types: 2.0 and true are not integers.
                let Some(number) = value.as_i64() else {
                    return Err(fail("expected an integer".into()));
                };
                if minimum.is_some_and(|minimum| number < minimum) {
                    return Err(fail(format!("must be at least {}", minimum.unwrap())));
                }
                if maximum.is_some_and(|maximum| number > maximum) {
                    return Err(fail(format!("must be at most {}", maximum.unwrap())));
                }
            }
            Schema::Number {
                minimum, maximum, ..
            } => {
                let Some(number) = value.as_f64().filter(|_| value.is_number()) else {
                    return Err(fail("expected a number".into()));
                };
                if minimum.is_some_and(|minimum| number < minimum) {
                    return Err(fail(format!("must be at least {}", minimum.unwrap())));
                }
                if maximum.is_some_and(|maximum| number > maximum) {
                    return Err(fail(format!("must be at most {}", maximum.unwrap())));
                }
            }
            Schema::Boolean { .. } => {
                if !value.is_boolean() {
                    return Err(fail("expected true or false".into()));
                }
            }
            Schema::Array {
                items,
                min_items,
                max_items,
                ..
            } => {
                let Some(list) = value.as_array() else {
                    return Err(fail("expected an array".into()));
                };
                if min_items.is_some_and(|minimum| list.len() < minimum) {
                    return Err(fail(format!("needs at least {} items", min_items.unwrap())));
                }
                if max_items.is_some_and(|maximum| list.len() > maximum) {
                    return Err(fail(format!("takes at most {} items", max_items.unwrap())));
                }
                for (index, item) in list.iter().enumerate() {
                    items.validate(item, &format!("{at}[{index}]"))?;
                }
            }
            Schema::Object {
                properties,
                required,
                ..
            } => {
                let Some(object) = value.as_object() else {
                    return Err(fail("expected an object".into()));
                };
                for name in required {
                    if !object.contains_key(name) {
                        return Err(fail(format!("missing \"{name}\"")));
                    }
                }
                for (name, given) in object {
                    let Some((_, schema)) = properties.iter().find(|(key, _)| key == name) else {
                        return Err(fail(format!("unknown property \"{name}\"")));
                    };
                    schema.validate(given, &format!("{at}.{name}"))?;
                }
            }
            Schema::OneOf { options, .. } => {
                if !options
                    .iter()
                    .any(|option| option.validate(value, at).is_ok())
                {
                    return Err(fail("matches none of the accepted shapes".into()));
                }
            }
            Schema::Given { schema } => {
                let Some(object) = value.as_object() else {
                    return Err(fail("expected an object".into()));
                };
                let names = |key: &str| -> Vec<&str> {
                    schema
                        .get(key)
                        .and_then(Value::as_array)
                        .map(|list| list.iter().filter_map(Value::as_str).collect())
                        .unwrap_or_default()
                };
                for name in names("required") {
                    if !object.contains_key(name) {
                        return Err(fail(format!("missing \"{name}\"")));
                    }
                }
                if schema.get("additionalProperties") == Some(&Value::Bool(false))
                    && let Some(properties) = schema.get("properties").and_then(Value::as_object)
                    && let Some(unknown) = object.keys().find(|key| !properties.contains_key(*key))
                {
                    return Err(fail(format!("unknown property \"{unknown}\"")));
                }
            }
            Schema::Structure { .. } => {
                if !value.is_object() && !value.is_array() {
                    return Err(fail("expected an object or an array".into()));
                }
            }
            Schema::Any { .. } => {}
        }
        Ok(())
    }
}
