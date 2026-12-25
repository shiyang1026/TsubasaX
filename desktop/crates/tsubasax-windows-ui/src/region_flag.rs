/// Supported ISO-3166-1 alpha-2 country/region codes bundled as circular vector SVG flags.
pub const SUPPORTED_FLAG_CODES: &[&str] = &[
    "jp", "hk", "tw", "sg", "us", "gb", "de", "fr", "kr", "ca", "au", "nl", "cn", "in", "ru", "tr",
    "br", "ch", "se", "my", "th", "vn", "ph", "id", "ie", "it", "es", "ae",
];

const REGION_KEYWORDS: &[(&[&str], &str)] = &[
    (
        &[
            "日本", "东京", "大阪", "札幌", "福冈", "tokyo", "osaka", "japan",
        ],
        "jp",
    ),
    (
        &["香港", "港服", "港线", "港节点", "hong kong", "hongkong"],
        "hk",
    ),
    (&["台湾", "台北", "高雄", "新北", "taiwan", "taipei"], "tw"),
    (&["新加坡", "狮城", "singapore"], "sg"),
    (
        &[
            "美国",
            "美西",
            "美东",
            "洛杉矶",
            "圣何塞",
            "硅谷",
            "西雅图",
            "纽约",
            "芝加哥",
            "达拉斯",
            "迈阿密",
            "凤凰城",
            "拉斯维加斯",
            "united states",
            "america",
            "los angeles",
            "san jose",
            "silicon valley",
            "seattle",
            "new york",
            "dallas",
            "chicago",
        ],
        "us",
    ),
    (&["韩国", "首尔", "春川", "korea", "seoul"], "kr"),
    (
        &["英国", "伦敦", "united kingdom", "britain", "london"],
        "gb",
    ),
    (&["德国", "法兰克福", "柏林", "germany", "frankfurt"], "de"),
    (&["法国", "巴黎", "france", "paris"], "fr"),
    (&["荷兰", "阿姆斯特丹", "netherlands", "amsterdam"], "nl"),
    (
        &[
            "加拿大",
            "多伦多",
            "温哥华",
            "蒙特利尔",
            "canada",
            "toronto",
            "vancouver",
        ],
        "ca",
    ),
    (
        &[
            "澳大利亚",
            "澳洲",
            "悉尼",
            "墨尔本",
            "australia",
            "sydney",
            "melbourne",
        ],
        "au",
    ),
    (
        &[
            "中国", "国内", "直连", "上海", "北京", "深圳", "广州", "杭州", "china",
        ],
        "cn",
    ),
    (&["印度", "孟买", "新德里", "india", "mumbai"], "in"),
    (&["俄罗斯", "莫斯科", "russia", "moscow"], "ru"),
    (&["土耳其", "伊斯坦布尔", "turkey", "istanbul"], "tr"),
    (&["巴西", "圣保罗", "brazil", "sao paulo"], "br"),
    (&["瑞士", "苏黎世", "switzerland", "zurich"], "ch"),
    (&["瑞典", "斯德哥尔摩", "sweden", "stockholm"], "se"),
    (&["马来西亚", "吉隆坡", "malaysia", "kuala lumpur"], "my"),
    (&["泰国", "曼谷", "thailand", "bangkok"], "th"),
    (&["越南", "胡志明", "河内", "vietnam"], "vn"),
    (&["菲律宾", "马尼拉", "philippines", "manila"], "ph"),
    (
        &["印尼", "印度尼西亚", "雅加达", "indonesia", "jakarta"],
        "id",
    ),
    (&["爱尔兰", "都柏林", "ireland", "dublin"], "ie"),
    (&["意大利", "米兰", "italy", "milan"], "it"),
    (&["西班牙", "马德里", "spain", "madrid"], "es"),
    (&["阿联酋", "迪拜", "dubai", "uae"], "ae"),
];

/// Normalizes a 2-letter ISO region code (case-insensitive) to a bundled circular flag code.
#[must_use]
pub fn normalize_flag_code(raw: &str) -> Option<&'static str> {
    let lower = raw.trim().to_ascii_lowercase();
    let mapped = match lower.as_str() {
        "uk" => "gb",
        other => other,
    };
    SUPPORTED_FLAG_CODES
        .iter()
        .copied()
        .find(|&code| code == mapped)
}

/// Infers a bundled circular flag code from an ISO code, Unicode flag emoji, or Chinese/English
/// country/city label commonly used in proxy node names.
#[must_use]
pub fn infer_country_code(label: &str) -> Option<&'static str> {
    let trimmed = label.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(exact) = normalize_flag_code(trimmed) {
        return Some(exact);
    }
    if let Some(emoji_code) = extract_flag_emoji_code(trimmed) {
        return Some(emoji_code);
    }

    let lower = trimmed.to_ascii_lowercase();
    if lower == "direct" {
        return Some("cn");
    }

    for (keywords, code) in REGION_KEYWORDS {
        if keywords.iter().any(|kw| matches_keyword(&lower, kw)) {
            return Some(code);
        }
    }

    // Token-level 2-letter ISO code detection (e.g., "US-LV-HY2-443", "HK-01", "JP_Tokyo").
    // Split on non-alphanumeric so unit suffixes like "50GB" or "4th" stay intact.
    for raw_token in trimmed.split(|c: char| !c.is_ascii_alphanumeric()) {
        if raw_token.len() == 2 && raw_token.chars().all(|c| c.is_ascii_alphabetic()) {
            let lower_tok = raw_token.to_ascii_lowercase();
            let ambiguous_english = matches!(
                lower_tok.as_str(),
                "in" | "it" | "my" | "id" | "us" | "es" | "de" | "se" | "ca" | "th" | "gb"
            );
            if ambiguous_english && !raw_token.chars().all(|c| c.is_ascii_uppercase()) {
                continue;
            }
            if let Some(code) = normalize_flag_code(&lower_tok) {
                return Some(code);
            }
        }
        if raw_token.eq_ignore_ascii_case("usa") {
            return Some("us");
        }
    }

    None
}

fn matches_keyword(haystack_lower: &str, keyword: &str) -> bool {
    if !keyword.is_ascii() {
        return haystack_lower.contains(keyword);
    }
    let bytes = haystack_lower.as_bytes();
    let kw_len = keyword.len();
    let mut start = 0;
    while let Some(pos) = haystack_lower[start..].find(keyword) {
        let abs = start + pos;
        let before_ok = abs == 0 || !bytes[abs - 1].is_ascii_alphanumeric();
        let after_idx = abs + kw_len;
        let after_ok = after_idx == bytes.len() || !bytes[after_idx].is_ascii_alphanumeric();
        if before_ok && after_ok {
            return true;
        }
        start = abs + 1;
    }
    false
}

fn extract_flag_emoji_code(text: &str) -> Option<&'static str> {
    const REGIONAL_A: u32 = 0x1F1E6;
    const REGIONAL_Z: u32 = 0x1F1FF;

    let chars: Vec<char> = text.chars().collect();
    for pair in chars.windows(2) {
        let a = u32::from(pair[0]);
        let b = u32::from(pair[1]);
        if (REGIONAL_A..=REGIONAL_Z).contains(&a) && (REGIONAL_A..=REGIONAL_Z).contains(&b) {
            let c1 = char::from(u8::try_from(a - REGIONAL_A).ok()? + b'a');
            let c2 = char::from(u8::try_from(b - REGIONAL_A).ok()? + b'a');
            let code = format!("{c1}{c2}");
            if let Some(found) = normalize_flag_code(&code) {
                return Some(found);
            }
        }
    }
    None
}

/// Asset path registered in `TsubasaXAssets` for a bundled circular SVG flag.
#[must_use]
pub fn flag_asset_path(code: &str) -> Option<String> {
    normalize_flag_code(code).map(|c| format!("flags/{c}.svg"))
}
