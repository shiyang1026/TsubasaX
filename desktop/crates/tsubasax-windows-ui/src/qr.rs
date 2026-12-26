use std::io::Cursor;
use std::path::Path;

use image::GrayImage;
use image::ImageFormat;
use image::Luma;
use qrcode::{Color, EcLevel, QrCode};
use thiserror::Error;
use url::Url;

use crate::core_ssot::parse_uri_prefer_ssot;
use crate::model::TsubasaNode;
use crate::presentation::is_valid_http_url;

const MAX_QR_IMAGE_BYTES: usize = 20 * 1024 * 1024;
const MAX_QR_IMAGE_DIMENSION: u32 = 8192;
const DEFAULT_QUIET_ZONE_MODULES: u32 = 4;

#[derive(Debug, Error)]
pub enum QrError {
    #[error("二维码内容为空")]
    EmptyPayload,
    #[error("生成二维码失败: {0}")]
    Encode(String),
    #[error("编码 PNG 图片失败: {0}")]
    ImageEncode(String),
    #[error("图片体积超过 20 MiB 上限")]
    ImageTooLarge,
    #[error("图片尺寸超过 8192×8192 上限")]
    ImageDimensionsTooLarge,
    #[error("读取图片文件失败: {0}")]
    Io(#[from] std::io::Error),
    #[error("无法解析图片格式: {0}")]
    ImageDecode(String),
    #[error("未在图片中识别到有效二维码")]
    NotFound,
}

/// Encodes `payload` into a clean black-on-white PNG QR code with a standard 4-module quiet zone.
pub fn generate_qr_png(payload: &str, module_px: u32) -> Result<Vec<u8>, QrError> {
    if payload.trim().is_empty() {
        return Err(QrError::EmptyPayload);
    }
    let scale = module_px.clamp(2, 32);
    let code = QrCode::with_error_correction_level(payload.as_bytes(), EcLevel::M)
        .map_err(|err| QrError::Encode(err.to_string()))?;

    let modules =
        u32::try_from(code.width()).map_err(|_| QrError::Encode("二维码尺寸溢出".to_string()))?;
    let total_modules = modules
        .checked_add(DEFAULT_QUIET_ZONE_MODULES * 2)
        .ok_or_else(|| QrError::Encode("二维码尺寸溢出".to_string()))?;
    let dim = total_modules
        .checked_mul(scale)
        .ok_or_else(|| QrError::Encode("二维码像素尺寸溢出".to_string()))?;

    let colors = code.to_colors();
    let mut img = GrayImage::from_pixel(dim, dim, Luma([255u8]));
    let stride = code.width();

    for my in 0..stride {
        for mx in 0..stride {
            if colors[my * stride + mx] != Color::Dark {
                continue;
            }
            let x0 = (u32::try_from(mx).unwrap_or(0) + DEFAULT_QUIET_ZONE_MODULES) * scale;
            let y0 = (u32::try_from(my).unwrap_or(0) + DEFAULT_QUIET_ZONE_MODULES) * scale;
            for dy in 0..scale {
                for dx in 0..scale {
                    img.put_pixel(x0 + dx, y0 + dy, Luma([0u8]));
                }
            }
        }
    }

    let mut out = Cursor::new(Vec::new());
    img.write_to(&mut out, ImageFormat::Png)
        .map_err(|err| QrError::ImageEncode(err.to_string()))?;
    Ok(out.into_inner())
}

/// Decodes one or more QR code payloads from encoded image bytes (PNG, JPEG, BMP, GIF, WebP).
pub fn decode_qr_from_image_bytes(bytes: &[u8]) -> Result<Vec<String>, QrError> {
    if bytes.is_empty() {
        return Err(QrError::ImageDecode("图片数据为空".to_string()));
    }
    if bytes.len() > MAX_QR_IMAGE_BYTES {
        return Err(QrError::ImageTooLarge);
    }

    let dyn_img =
        image::load_from_memory(bytes).map_err(|err| QrError::ImageDecode(err.to_string()))?;
    let (w, h) = (dyn_img.width(), dyn_img.height());
    if w == 0 || h == 0 {
        return Err(QrError::ImageDecode("图片尺寸无效".to_string()));
    }
    if w > MAX_QR_IMAGE_DIMENSION || h > MAX_QR_IMAGE_DIMENSION {
        return Err(QrError::ImageDimensionsTooLarge);
    }

    let luma = dyn_img.to_luma8();
    let results = decode_luma(&luma, false);
    if !results.is_empty() {
        return Ok(results);
    }
    // Retry inverted luminance for dark-background / light-foreground QR codes.
    let inverted = decode_luma(&luma, true);
    if !inverted.is_empty() {
        return Ok(inverted);
    }
    Err(QrError::NotFound)
}

/// Loads an image file from disk (enforcing the 20 MiB cap) and decodes any QR codes inside it.
pub fn decode_qr_from_file(path: &Path) -> Result<Vec<String>, QrError> {
    let meta = std::fs::metadata(path)?;
    if meta.len() > MAX_QR_IMAGE_BYTES as u64 {
        return Err(QrError::ImageTooLarge);
    }
    let bytes = std::fs::read(path)?;
    decode_qr_from_image_bytes(&bytes)
}

fn decode_luma(luma: &GrayImage, invert: bool) -> Vec<String> {
    let w = luma.width() as usize;
    let h = luma.height() as usize;
    let raw = luma.as_raw();
    let mut prepared = rqrr::PreparedImage::prepare_from_greyscale(w, h, |x, y| {
        let px = raw[y * w + x];
        if invert { 255u8.saturating_sub(px) } else { px }
    });
    let grids = prepared.detect_grids();
    let mut payloads = Vec::new();
    for grid in grids {
        if let Ok((_, content)) = grid.decode() {
            let trimmed = content.trim().to_string();
            if !trimmed.is_empty() && !payloads.contains(&trimmed) {
                payloads.push(trimmed);
            }
        }
    }
    payloads
}

#[derive(Debug, Clone, PartialEq)]
pub enum DeepLinkPayload {
    Node(Box<TsubasaNode>),
    Subscription { url: String, name: String },
}

/// Parses a `tsubasa://` node URI or a `tsubasax://...?url=...&name=...` subscription link
/// (aligned with iOS `extractTsubasaXSubscription`).
pub fn parse_deep_link_url(raw: &str) -> Result<DeepLinkPayload, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("链接不能为空".to_string());
    }
    if trimmed.chars().any(|c| matches!(c, '\r' | '\n' | '\0')) {
        return Err("链接包含非法控制字符".to_string());
    }

    let parsed = Url::parse(trimmed).map_err(|err| format!("无法解析链接: {err}"))?;
    match parsed.scheme().to_ascii_lowercase().as_str() {
        "tsubasa" => {
            let node = parse_uri_prefer_ssot(trimmed)?;
            Ok(DeepLinkPayload::Node(Box::new(node)))
        }
        "tsubasax" => {
            let mut sub_url = String::new();
            let mut sub_name = String::new();
            for (k, v) in parsed.query_pairs() {
                match k.as_ref() {
                    "url" if sub_url.is_empty() => sub_url = v.trim().to_string(),
                    "name" if sub_name.is_empty() => sub_name = v.trim().to_string(),
                    _ => {}
                }
            }
            if sub_url.is_empty() || !is_valid_http_url(&sub_url) {
                return Err("tsubasax:// 链接中缺少有效的 http(s) 订阅地址".to_string());
            }
            let resolved_name = if sub_name.is_empty() {
                Url::parse(&sub_url)
                    .ok()
                    .and_then(|u| u.host_str().map(ToString::to_string))
                    .filter(|h| !h.is_empty())
                    .unwrap_or_else(|| "导入订阅".to_string())
            } else {
                sub_name
            };
            Ok(DeepLinkPayload::Subscription {
                url: sub_url,
                name: resolved_name,
            })
        }
        other => Err(format!("不支持的协议: {other}://")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qr_roundtrip_tsubasa_uri() {
        let uri = "tsubasa://secret-pass@jp.example.com:443?transport=auto&obfs=tls&sni=cdn.example.com#Tokyo-01";
        let Ok(png) = generate_qr_png(uri, 6) else {
            panic!("generate qr png failed");
        };
        assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));

        let Ok(decoded) = decode_qr_from_image_bytes(&png) else {
            panic!("decode qr png failed");
        };
        assert_eq!(decoded, vec![uri.to_string()]);
    }

    #[test]
    fn qr_decode_inverted_image_succeeds() {
        let uri = "tsubasa://pass123@1.2.3.4:443#HK-01";
        let Ok(png) = generate_qr_png(uri, 6) else {
            panic!("generate failed");
        };
        let Ok(loaded) = image::load_from_memory(&png) else {
            panic!("load failed");
        };
        let mut img = loaded.to_luma8();
        for p in img.pixels_mut() {
            p[0] = 255 - p[0];
        }
        let mut buf = Cursor::new(Vec::new());
        assert!(img.write_to(&mut buf, ImageFormat::Png).is_ok());

        let Ok(decoded) = decode_qr_from_image_bytes(&buf.into_inner()) else {
            panic!("decode inverted failed");
        };
        assert_eq!(decoded, vec![uri.to_string()]);
    }

    #[test]
    fn qr_rejects_empty_and_corrupt_inputs() {
        assert!(matches!(
            generate_qr_png("   ", 6),
            Err(QrError::EmptyPayload)
        ));
        assert!(matches!(
            decode_qr_from_image_bytes(b"not an image"),
            Err(QrError::ImageDecode(_))
        ));
        let blank = GrayImage::from_pixel(64, 64, Luma([255u8]));
        let mut buf = Cursor::new(Vec::new());
        assert!(blank.write_to(&mut buf, ImageFormat::Png).is_ok());
        assert!(matches!(
            decode_qr_from_image_bytes(&buf.into_inner()),
            Err(QrError::NotFound)
        ));
    }

    #[test]
    fn deep_link_parses_tsubasa_and_tsubasax() {
        let node_link = "tsubasa://p%40ss@sg.example.com:443?transport=udp&obfs=tls#SG-01";
        match parse_deep_link_url(node_link) {
            Ok(DeepLinkPayload::Node(node)) => {
                assert_eq!(node.name, "SG-01");
                assert_eq!(node.server, "sg.example.com:443");
                assert_eq!(node.password, "p@ss");
                assert!(node.obfs);
            }
            other => panic!("expected node payload, got {other:?}"),
        }

        let sub_link = "tsubasax://install-config?url=https%3A%2F%2Fsub.example.com%2Fsub%2Ftok123&name=My%20Airport";
        match parse_deep_link_url(sub_link) {
            Ok(DeepLinkPayload::Subscription { url, name }) => {
                assert_eq!(url, "https://sub.example.com/sub/tok123");
                assert_eq!(name, "My Airport");
            }
            other => panic!("expected subscription payload, got {other:?}"),
        }

        assert!(parse_deep_link_url("tsubasax://install-config?url=ftp://bad.host/x").is_err());
        assert!(parse_deep_link_url("https://example.com/sub").is_err());
    }
}
