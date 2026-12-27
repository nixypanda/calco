//! Reads one JSON field and a bounded list of photos from an untrusted upload.

use axum::extract::Multipart;
use axum::extract::multipart::{Field, MultipartRejection};
use axum::http::StatusCode;

use super::http::{AssistantHttpResult, failure, rejected};
use crate::assistant::app::{FoodImageLimits, FoodImageSanitizer, ImageError, SanitizedFoodPhoto};

type UploadResult<T> = Result<T, Box<AssistantHttpResult>>;

pub(super) struct Upload {
    pub(super) json: Vec<u8>,
    pub(super) photos: Vec<SanitizedFoodPhoto>,
}

pub(super) async fn read_upload(
    multipart: Result<Multipart, MultipartRejection>,
    json_field: &'static str,
    max_json_bytes: usize,
    images: Option<&dyn FoodImageSanitizer>,
) -> UploadResult<Upload> {
    let mut multipart = match multipart {
        Ok(value) => value,
        Err(error) if error.status() == StatusCode::PAYLOAD_TOO_LARGE => {
            return Err(payload_too_large());
        }
        Err(_) => {
            return Err(invalid_multipart(
                "multipart extractor rejected the request",
            ));
        }
    };
    let mut json = None;
    let mut photos = Vec::new();
    let mut raw_bytes = 0;
    let mut sanitized_bytes = 0;
    loop {
        let field = match multipart.next_field().await {
            Ok(Some(field)) => field,
            Ok(None) => break,
            Err(error) if error.status() == StatusCode::PAYLOAD_TOO_LARGE => {
                return Err(payload_too_large());
            }
            Err(_) => return Err(invalid_multipart("could not read multipart field")),
        };
        match field.name() {
            Some(name) if name == json_field && field.file_name().is_none() && json.is_none() => {
                json = Some(read_field(field, max_json_bytes).await?);
            }
            Some("photos") if field.file_name().is_some() => {
                let Some(images) = images else {
                    return Err(image_failure(ImageError::NotSupported));
                };
                let limits = images.limits();
                if photos.len() >= limits.max_images {
                    return Err(rejected(
                        StatusCode::BAD_REQUEST,
                        "too_many_photos",
                        "too many photos are attached",
                        "photo count exceeded limit",
                    )
                    .into());
                }
                let mime_type = field.content_type().unwrap_or_default().to_owned();
                let bytes = read_photo(field, raw_bytes, limits).await?;
                raw_bytes += bytes.len();
                let photo = images
                    .sanitize(&mime_type, bytes)
                    .await
                    .map_err(image_failure)?;
                sanitized_bytes += photo.bytes.len();
                if sanitized_bytes > limits.max_total_bytes {
                    return Err(image_failure(ImageError::EncodedTooLarge));
                }
                photos.push(photo);
            }
            _ => {
                return Err(rejected(
                    StatusCode::BAD_REQUEST,
                    "unexpected_field",
                    "request contains an unexpected field",
                    "unexpected or repeated multipart field",
                )
                .into());
            }
        }
    }
    let json = json.ok_or_else(|| invalid_multipart("JSON field is missing"))?;
    Ok(Upload { json, photos })
}

async fn read_field(mut field: Field<'_>, max_bytes: usize) -> UploadResult<Vec<u8>> {
    let mut bytes = Vec::new();
    loop {
        let chunk = match field.chunk().await {
            Ok(Some(chunk)) => chunk,
            Ok(None) => return Ok(bytes),
            Err(error) if error.status() == StatusCode::PAYLOAD_TOO_LARGE => {
                return Err(payload_too_large());
            }
            Err(_) => return Err(invalid_multipart("could not read a field")),
        };
        if chunk.len() > max_bytes.saturating_sub(bytes.len()) {
            return Err(payload_too_large());
        }
        bytes.extend_from_slice(&chunk);
    }
}

async fn read_photo(
    field: Field<'_>,
    raw_bytes: usize,
    limits: FoodImageLimits,
) -> UploadResult<Vec<u8>> {
    let allowed = limits
        .max_bytes_per_image
        .min(limits.max_total_bytes.saturating_sub(raw_bytes));
    read_field(field, allowed).await
}

fn image_failure(error: ImageError) -> Box<AssistantHttpResult> {
    Box::new(match error {
        ImageError::NotSupported => rejected(
            StatusCode::BAD_REQUEST,
            "photos_not_supported",
            "this assistant does not support photos",
            "photo supplied to text-only assistant",
        ),
        ImageError::Empty => rejected(
            StatusCode::BAD_REQUEST,
            "photo_empty",
            "photos cannot be empty",
            "image sanitizer received an empty photo",
        ),
        ImageError::UnsupportedType => rejected(
            StatusCode::BAD_REQUEST,
            "photo_unsupported_type",
            "photos must be JPEG, PNG, or WebP",
            "photo declared an unsupported content type",
        ),
        ImageError::TypeMismatch => rejected(
            StatusCode::BAD_REQUEST,
            "photo_type_mismatch",
            "a photo's contents do not match its file type",
            "detected photo format did not match declared content type",
        ),
        ImageError::InvalidData => rejected(
            StatusCode::BAD_REQUEST,
            "photo_invalid",
            "a photo could not be read; choose a valid JPEG, PNG, or WebP image",
            "photo could not be decoded or normalized",
        ),
        ImageError::DimensionsTooLarge => rejected(
            StatusCode::BAD_REQUEST,
            "photo_dimensions_too_large",
            "a photo has too many pixels; use a photo at or below 50 megapixels",
            "photo dimensions exceeded pixel limit",
        ),
        ImageError::EncodedTooLarge => rejected(
            StatusCode::PAYLOAD_TOO_LARGE,
            "photo_too_large",
            "a photo is too large after processing",
            "processed photo exceeded byte limit",
        ),
        ImageError::Internal => failure(
            StatusCode::INTERNAL_SERVER_ERROR,
            "assistant_error",
            "assistant request failed",
        ),
    })
}

fn invalid_multipart(reason: &'static str) -> Box<AssistantHttpResult> {
    Box::new(rejected(
        StatusCode::BAD_REQUEST,
        "invalid_multipart",
        "request upload could not be read",
        reason,
    ))
}

fn payload_too_large() -> Box<AssistantHttpResult> {
    Box::new(rejected(
        StatusCode::PAYLOAD_TOO_LARGE,
        "payload_too_large",
        "request is too large",
        "request exceeded an upload limit",
    ))
}
