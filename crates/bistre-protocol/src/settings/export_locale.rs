//! Resolved locale metadata and localized labels for self-contained HTML5 thread exports.

/// Resolved locale metadata and localized labels for self-contained HTML5 thread exports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HtmlExportLocale {
    pub lang: String,
    pub dir: &'static str,
    pub untitled_title: std::borrow::Cow<'static, str>,
    pub roles: [std::borrow::Cow<'static, str>; 5],
}

impl HtmlExportLocale {
    /// Resolves normalized language tag, text direction (`ltr`/`rtl`), and localized labels.
    #[must_use]
    pub fn from_locale(raw: &str) -> Self {
        let base = raw
            .trim()
            .split(['-', '_'])
            .next()
            .unwrap_or_default()
            .trim();
        let lang = if (2..=8).contains(&base.len()) && base.bytes().all(|b| b.is_ascii_alphabetic())
        {
            base.to_ascii_lowercase()
        } else {
            "en".to_owned()
        };
        let dir = if matches!(
            lang.as_str(),
            "ar" | "he" | "fa" | "ur" | "ps" | "sd" | "yi"
        ) {
            "rtl"
        } else {
            "ltr"
        };
        let (untitled, roles) = match lang.as_str() {
            "vi" => (
                "Cuộc trò chuyện chưa đặt tên",
                ["Bạn", "Trợ lý", "Hệ thống", "Công cụ", "Tóm tắt"],
            ),
            "ar" => (
                "محادثة بلا عنوان",
                ["أنت", "المساعد", "النظام", "الأداة", "ملخص"],
            ),
            _ => (
                "Untitled conversation",
                ["You", "Assistant", "System", "Tool", "Summary"],
            ),
        };
        Self {
            lang,
            dir,
            untitled_title: std::borrow::Cow::Borrowed(untitled),
            roles: roles.map(std::borrow::Cow::Borrowed),
        }
    }

    /// Returns the localized speaker label for a conversation node role.
    #[must_use]
    pub fn role_label(&self, role: crate::NodeRole) -> &str {
        let [user, assistant, system, tool, _summary] = &self.roles;
        match role {
            crate::NodeRole::User => user,
            crate::NodeRole::Assistant => assistant,
            crate::NodeRole::System | crate::NodeRole::Unknown => system,
            crate::NodeRole::Tool => tool,
        }
    }

    /// Returns the CSS class slug for a conversation node role.
    #[must_use]
    pub const fn role_slug(role: crate::NodeRole) -> &'static str {
        match role {
            crate::NodeRole::User => "user",
            crate::NodeRole::Assistant => "assistant",
            crate::NodeRole::System => "system",
            crate::NodeRole::Tool => "tool",
            crate::NodeRole::Unknown => "unknown",
        }
    }
}
