use super::*;

fn sample_item(id: &str, token: &str, label: &str, desc: &str) -> ActionItemInput {
    ActionItemInput {
        id: id.to_owned(),
        trigger: ActionTriggerKind::Slash,
        source: ActionSourceKind::SlashCommand,
        command_text: token.to_owned(),
        label: label.to_owned(),
        description: desc.to_owned(),
        section: String::new(),
        badge: String::new(),
        shortcut: String::new(),
        keywords: Vec::new(),
        usage_count: 0,
        recency_ms: 0,
        is_key_combo: false,
        icon_key: String::new(),
    }
}

#[test]
fn parse_action_trigger_routes_slash_mention_and_palette() {
    let slash = parse_action_trigger("  /comp");
    assert_eq!(slash.trigger, ActionTriggerKind::Slash);
    assert_eq!(slash.prefix, "/");
    assert_eq!(slash.query, "comp");
    assert_eq!(slash.replace_start, 2);

    let mention = parse_action_trigger("check @file:src/main.rs");
    assert_eq!(mention.trigger, ActionTriggerKind::Mention);
    assert_eq!(mention.prefix, "@");
    assert_eq!(mention.query, "file:src/main.rs");
    assert_eq!(mention.replace_start, 6);

    let email = parse_action_trigger("user@example.com");
    assert_eq!(email.trigger, ActionTriggerKind::Palette);
    assert_eq!(email.prefix, "");

    let spaced_slash = parse_action_trigger("/btw what is rust");
    assert_eq!(spaced_slash.trigger, ActionTriggerKind::Palette);
}

#[test]
fn query_action_stream_ranks_exact_prefix_fuzzy_and_usage() {
    let mut skill_hi = sample_item("p1", "/skill:1", "Compare drafts", "Skill body");
    skill_hi.source = ActionSourceKind::Skill;
    skill_hi.usage_count = 12;

    let mut skill_lo = sample_item("p2", "/skill:2", "Compare drafts", "Skill body");
    skill_lo.source = ActionSourceKind::Skill;
    skill_lo.usage_count = 2;

    let req = ActionQueryRequest {
        trigger: ActionTriggerKind::Slash,
        query: "compare".to_owned(),
        raw_input: None,
        limit: 10,
        items: vec![
            skill_lo,
            sample_item("c1", "/compare", "/compare", "Compare sibling branches"),
            skill_hi,
            sample_item("c2", "/clear", "/clear", "Start a new chat"),
        ],
    };
    let proj = query_action_stream(&req);
    assert_eq!(proj.schema_version, ACTION_STREAM_SCHEMA_VERSION);
    assert_eq!(proj.total_matches, 3);
    let ids: Vec<&str> = proj.items.iter().map(|i| i.id.as_str()).collect();
    assert_eq!(ids, vec!["c1", "p1", "p2"]);
}

#[test]
fn fuzzy_acronym_and_unicode_queries_match_deterministically() {
    let mut a1 = sample_item("a1", "new_chat", "New Folio", "Create chat");
    a1.trigger = ActionTriggerKind::Palette;
    a1.source = ActionSourceKind::BuiltinCommand;

    let mut a2 = sample_item("a2", "settings", "Settings", "Open settings");
    a2.trigger = ActionTriggerKind::Palette;
    a2.source = ActionSourceKind::BuiltinCommand;

    let mut a3 = sample_item("a3", "ar", "البحث في المحادثة", "بحث");
    a3.trigger = ActionTriggerKind::Palette;
    a3.source = ActionSourceKind::BuiltinCommand;

    let acronym = query_action_stream(&ActionQueryRequest {
        trigger: ActionTriggerKind::Palette,
        query: "nf".to_owned(),
        raw_input: None,
        limit: 10,
        items: vec![a2.clone(), a1.clone()],
    });
    assert_eq!(acronym.items.len(), 1);
    assert_eq!(acronym.items.first().map(|i| i.id.as_str()), Some("a1"));

    let arabic = query_action_stream(&ActionQueryRequest {
        trigger: ActionTriggerKind::Palette,
        query: "المحادثة".to_owned(),
        raw_input: None,
        limit: 10,
        items: vec![a1, a2, a3],
    });
    assert_eq!(arabic.items.len(), 1);
    assert_eq!(arabic.items.first().map(|i| i.id.as_str()), Some("a3"));
}

#[test]
fn unknown_action_enums_round_trip_and_reject_bad_tags() -> Result<(), Box<dyn std::error::Error>> {
    let proj = ActionStreamProjection {
        schema_version: ACTION_STREAM_SCHEMA_VERSION,
        route: ActionTriggerRoute {
            trigger: ActionTriggerKind::Unknown,
            prefix: String::new(),
            query: "q".to_owned(),
            replace_start: 0,
            replace_end: 1,
        },
        total_matches: 1,
        items: vec![ActionStreamItem {
            id: "u1".to_owned(),
            source: ActionSourceKind::Unknown,
            command_text: String::new(),
            label: "Unknown".to_owned(),
            description: String::new(),
            section: String::new(),
            badge: String::new(),
            shortcut: String::new(),
            is_key_combo: false,
            icon_key: String::new(),
            score: 0,
        }],
    };
    let encoded = crate::encode_action_stream_projection(&proj)?;
    let decoded = crate::decode_action_stream_projection(&encoded)?;
    assert_eq!(decoded, proj);

    let mut bad_route = crate::encode_action_trigger_route(&proj.route)?;
    if let Some(tag) = bad_route.get_mut(1) {
        *tag = 99;
    }
    assert!(crate::decode_action_trigger_route(&bad_route).is_err());
    Ok(())
}
