mod wav;

use serde_json::{Value, json};
use std::env;
use std::fs;
use std::io::Read;
use std::path::PathBuf;
use tiny_http::{Header, Response, Server, StatusCode};

const MAX_BODY_BYTES: u64 = 64 * 1024 * 1024;
const DEFAULT_LANGUAGE: &str = "en";

type HttpResponse = Response<std::io::Cursor<Vec<u8>>>;

struct Config {
    host: String,
    port: u16,
    models: PathBuf,
    threads: usize,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            host: "127.0.0.1".to_string(),
            port: 12017,
            models: PathBuf::from(
                env::var("TINYASR_MODELS_DIR").unwrap_or_else(|_| "models".to_string()),
            ),
            threads: env::var("TINYASR_THREADS")
                .ok()
                .and_then(|value| value.parse().ok())
                .unwrap_or(4),
        }
    }
}

#[derive(Default)]
struct Upload {
    file: Vec<u8>,
    language: Option<String>,
    model: Option<String>,
    response_format: Option<String>,
}

struct TranscriptionResult {
    text: String,
    language: String,
    duration: f32,
}

fn main() {
    if let Err(error) = run() {
        eprintln!("paseo-tinyasr: {error}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), String> {
    let Some(config) = parse_args()? else {
        return Ok(());
    };
    let address = format!("{}:{}", config.host, config.port);
    let vad_path = config.models.join("silero_vad.onnx");
    let vad_bytes = fs::read(&vad_path)
        .map_err(|error| format!("cannot read {}: {error}", vad_path.display()))?;
    let mut models = tinyasr::Models::load_file(config.models.join("en-ru-uk.tzf"), &vad_path)
        .map_err(|error| format!("cannot load TinyASR model: {error}"))?;
    models.set_threads(config.threads);
    let para_path = config.models.join("tinypar.tpar");
    if para_path.exists() {
        models
            .set_para_file(Some(&para_path))
            .map_err(|error| format!("cannot load tinypar model: {error}"))?;
    }
    let lid_bytes = fs::read(config.models.join("tinylid.bin"))
        .map_err(|error| format!("cannot read TinyLID model: {error}"))?;
    let mut lid = tinyasr::lid::Model::from_bytes(&lid_bytes)
        .map_err(|error| format!("cannot load TinyLID model: {error}"))?;
    lid.set_vad(&vad_bytes)
        .map_err(|error| format!("cannot initialize TinyLID VAD: {error}"))?;
    lid.set_threads(config.threads);
    let languages: Vec<String> = models.langs().into_iter().map(str::to_owned).collect();

    let server =
        Server::http(&address).map_err(|error| format!("cannot listen on {address}: {error}"))?;
    eprintln!(
        "paseo-tinyasr {} listening on http://{address} (tinyasr {}, commit {}, models: {})",
        env!("CARGO_PKG_VERSION"),
        upstream_version(),
        upstream_commit(),
        config.models.display()
    );

    for mut request in server.incoming_requests() {
        let method = request.method().as_str().to_string();
        let url = request.url().split('?').next().unwrap_or("/").to_string();
        let content_type = request
            .headers()
            .iter()
            .find(|header| header.field.equiv("Content-Type"))
            .map(|header| header.value.as_str().to_string())
            .unwrap_or_default();
        let mut body = Vec::new();
        let read_result = request
            .as_reader()
            .take(MAX_BODY_BYTES + 1)
            .read_to_end(&mut body);
        let response = match read_result {
            Err(error) => error_response(400, &format!("could not read request: {error}")),
            Ok(_) if body.len() as u64 > MAX_BODY_BYTES => {
                error_response(413, "audio upload is too large")
            }
            Ok(_) => handle_request(
                &method,
                &url,
                &content_type,
                &body,
                &models,
                &lid,
                &languages,
            ),
        };
        if let Err(error) = request.respond(response) {
            eprintln!("paseo-tinyasr: could not respond to request: {error}");
        }
    }
    Ok(())
}

fn parse_args() -> Result<Option<Config>, String> {
    let mut config = Config::default();
    if let Ok(listen) = env::var("TINYASR_LISTEN") {
        let (host, port) = listen
            .rsplit_once(':')
            .ok_or_else(|| "TINYASR_LISTEN must be host:port".to_string())?;
        config.host = host.to_string();
        config.port = port
            .parse()
            .map_err(|_| "TINYASR_LISTEN has an invalid port".to_string())?;
    }
    let mut args = env::args().skip(1);
    while let Some(argument) = args.next() {
        let mut value = |name: &str| args.next().ok_or_else(|| format!("{name} needs a value"));
        match argument.as_str() {
            "--help" | "-h" => {
                print_help();
                return Ok(None);
            }
            "--version" | "-V" => {
                println!(
                    "paseo-tinyasr {} (tinyasr {}, commit {})",
                    env!("CARGO_PKG_VERSION"),
                    upstream_version(),
                    upstream_commit()
                );
                return Ok(None);
            }
            "--host" => config.host = value("--host")?,
            "--port" => {
                config.port = value("--port")?
                    .parse()
                    .map_err(|_| "invalid --port".to_string())?;
            }
            "--models" => config.models = PathBuf::from(value("--models")?),
            "--threads" => {
                config.threads = value("--threads")?
                    .parse::<usize>()
                    .map_err(|_| "invalid --threads".to_string())?
                    .max(1);
            }
            other => return Err(format!("unexpected argument: {other} (see --help)")),
        }
    }
    if config.port == 0 {
        return Err("invalid --port".to_string());
    }
    Ok(Some(config))
}

fn print_help() {
    println!(
        "paseo-tinyasr {} (tinyasr {}, commit {})\n\
         OpenAI-compatible TinyASR transcription adapter for Paseo.\n\n\
         Usage: paseo-tinyasr [OPTIONS]\n\n\
         Options:\n\
         \x20 --host ADDRESS           Listen address (default 127.0.0.1)\n\
         \x20 --port PORT             Listen port (default 12017)\n\
         \x20 --models DIRECTORY       Model directory (default ./models)\n\
         \x20 --threads N             Recognition threads (default 4)\n\
         \x20 --version               Print version information\n\
         \x20 --help                  Print this help\n\n\
         Environment:\n\
         \x20 TINYASR_LISTEN          host:port, used when no CLI listen flags are given\n\
         \x20 TINYASR_MODELS_DIR      Model directory\n\
         \x20 TINYASR_THREADS        Recognition threads",
        env!("CARGO_PKG_VERSION"),
        upstream_version(),
        upstream_commit()
    );
}

fn upstream_version() -> &'static str {
    option_env!("TINYASR_UPSTREAM_VERSION").unwrap_or("unknown")
}

fn upstream_commit() -> &'static str {
    option_env!("TINYASR_UPSTREAM_COMMIT").unwrap_or("unknown")
}

fn handle_request(
    method: &str,
    url: &str,
    content_type: &str,
    body: &[u8],
    models: &tinyasr::Models,
    lid: &tinyasr::lid::Model,
    languages: &[String],
) -> HttpResponse {
    if method == "GET" && url == "/health" {
        return json_response(200, json!({"status": "ok"}));
    }
    if method == "GET" && url == "/" {
        return json_response(
            200,
            json!({"service": "paseo-tinyasr", "version": env!("CARGO_PKG_VERSION")}),
        );
    }
    if method == "GET" && url == "/v1/models" {
        return json_response(
            200,
            json!({
                "object": "list",
                "data": [{"id": "tinyasr", "object": "model", "owned_by": "tinyasr"}],
                "default": "tinyasr"
            }),
        );
    }
    if method == "GET" && url == "/v1/languages" {
        let data: Vec<Value> = languages
            .iter()
            .map(|language| json!({"code": language}))
            .collect();
        return json_response(200, json!({"object": "list", "data": data}));
    }
    if method != "POST" || url != "/v1/audio/transcriptions" {
        return error_response(404, "not found");
    }

    let upload = match parse_multipart(body, content_type) {
        Ok(upload) => upload,
        Err(error) => return error_response(400, &error),
    };
    if let Some(model) = upload
        .model
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        if !["tinyasr", "tinyasr-en-ru-uk", "whisper-1"].contains(&model) {
            return error_response(400, &format!("unsupported model '{model}'"));
        }
    }
    if upload.file.len() < 3200 {
        return error_response(400, "audio file is too short");
    }
    let samples = match wav::decode_pcm16_wav(&upload.file) {
        Ok(samples) => samples,
        Err(error) => return error_response(415, &error),
    };
    if samples.len() < 1600 {
        return error_response(400, "audio file is too short");
    }

    let requested_language = upload
        .language
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty());
    let language = match requested_language {
        None => detect_language(lid, &samples, languages),
        Some(value) if value.eq_ignore_ascii_case("auto") => {
            detect_language(lid, &samples, languages)
        }
        Some(value) => value.replace('_', "-").to_lowercase(),
    };
    let result = match transcribe(models, &language, &samples) {
        Ok(result) => result,
        Err(error) => return error_response(400, &error),
    };
    let format = upload
        .response_format
        .as_deref()
        .unwrap_or("json")
        .to_lowercase();
    match format.as_str() {
        "json" => json_response(
            200,
            json!({"text": result.text, "language": result.language}),
        ),
        "text" => response(200, "text/plain; charset=utf-8", result.text),
        "verbose_json" => json_response(
            200,
            json!({
                "text": result.text,
                "language": result.language,
                "duration": result.duration
            }),
        ),
        _ => error_response(400, &format!("unsupported response_format '{format}'")),
    }
}

fn detect_language(lid: &tinyasr::lid::Model, samples: &[f32], languages: &[String]) -> String {
    let candidates: Vec<&str> = languages.iter().map(String::as_str).collect();
    lid.detect(samples, &candidates)
        .map(|(language, _)| language)
        .unwrap_or_else(|| DEFAULT_LANGUAGE.to_string())
}

fn transcribe(
    models: &tinyasr::Models,
    language: &str,
    samples: &[f32],
) -> Result<TranscriptionResult, String> {
    let mut transcription = tinyasr::Transcription::new(models, language, tinyasr::DEFAULT_BEAM)?;
    transcription.push(samples);
    transcription.finish();
    let detected_language = transcription.lang().to_string();
    let mut text = String::new();
    for words in transcription {
        for word in words {
            if !text.is_empty() && !word.join {
                text.push(' ');
            }
            text.push_str(&word.text);
        }
    }
    Ok(TranscriptionResult {
        text,
        language: detected_language,
        duration: samples.len() as f32 / 16_000.0,
    })
}

fn parse_multipart(body: &[u8], content_type: &str) -> Result<Upload, String> {
    let boundary = content_type
        .split(';')
        .map(str::trim)
        .find_map(|part| part.strip_prefix("boundary="))
        .map(|value| value.trim_matches('"'))
        .filter(|value| !value.is_empty())
        .ok_or_else(|| "multipart boundary is missing".to_string())?;
    let marker = format!("--{boundary}").into_bytes();
    let mut cursor = find_subslice(body, &marker, 0)
        .ok_or_else(|| "multipart boundary not found".to_string())?;
    let mut upload = Upload::default();

    loop {
        let after_marker = cursor + marker.len();
        if body.get(after_marker..after_marker + 2) == Some(&b"--"[..]) {
            break;
        }
        if body.get(after_marker..after_marker + 2) != Some(&b"\r\n"[..]) {
            return Err("invalid multipart boundary".to_string());
        }
        let headers_start = after_marker + 2;
        let headers_end = find_subslice(body, b"\r\n\r\n", headers_start)
            .ok_or_else(|| "multipart headers are incomplete".to_string())?;
        let headers = std::str::from_utf8(&body[headers_start..headers_end])
            .map_err(|_| "multipart headers are not UTF-8".to_string())?;
        let data_start = headers_end + 4;
        let next = find_subslice(body, &marker, data_start)
            .ok_or_else(|| "multipart part is not terminated".to_string())?;
        let data_end = next
            .checked_sub(2)
            .ok_or_else(|| "invalid multipart part".to_string())?;
        if data_end < data_start {
            return Err("invalid multipart part".to_string());
        }
        let name = header_name(headers).ok_or_else(|| "multipart part has no name".to_string())?;
        let data = &body[data_start..data_end];
        match name.as_str() {
            "file" => upload.file = data.to_vec(),
            "language" => upload.language = Some(String::from_utf8_lossy(data).into_owned()),
            "model" => upload.model = Some(String::from_utf8_lossy(data).into_owned()),
            "response_format" => {
                upload.response_format = Some(String::from_utf8_lossy(data).into_owned())
            }
            _ => {}
        }
        cursor = next;
    }
    if upload.file.is_empty() {
        return Err("the uploaded file is empty".to_string());
    }
    Ok(upload)
}

fn header_name(headers: &str) -> Option<String> {
    let disposition = headers.lines().find(|line| {
        line.to_ascii_lowercase()
            .starts_with("content-disposition:")
    })?;
    disposition.split(';').find_map(|part| {
        let (key, value) = part.split_once('=')?;
        if key.trim().eq_ignore_ascii_case("name") {
            Some(value.trim().trim_matches('"').to_string())
        } else {
            None
        }
    })
}

fn find_subslice(haystack: &[u8], needle: &[u8], start: usize) -> Option<usize> {
    if needle.is_empty() || start > haystack.len() || needle.len() > haystack.len() {
        return None;
    }
    haystack[start..]
        .windows(needle.len())
        .position(|window| window == needle)
        .map(|position| position + start)
}

fn json_response(status: u16, value: Value) -> HttpResponse {
    response(status, "application/json", value.to_string())
}

fn error_response(status: u16, message: &str) -> HttpResponse {
    json_response(status, json!({"error": {"message": message}}))
}

fn response(status: u16, content_type: &str, body: String) -> HttpResponse {
    let header = Header::from_bytes(b"Content-Type", content_type.as_bytes())
        .expect("content type must be a valid header");
    Response::from_string(body)
        .with_status_code(StatusCode(status))
        .with_header(header)
}

#[cfg(test)]
mod tests {
    use super::{find_subslice, parse_multipart};

    #[test]
    fn finds_binary_boundaries() {
        assert_eq!(
            find_subslice(b"abc--boundary--xyz", b"--boundary", 0),
            Some(3)
        );
        assert_eq!(find_subslice(b"abc", b"", 0), None);
    }

    #[test]
    fn parses_paseo_multipart_fields() {
        let body = b"--x\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\ntinyasr\r\n--x\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nen\r\n--x\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n--x\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\nRIFF\x00\x01\r\n--x--\r\n";
        let upload = parse_multipart(body, "multipart/form-data; boundary=x").unwrap();
        assert_eq!(upload.model.as_deref(), Some("tinyasr"));
        assert_eq!(upload.language.as_deref(), Some("en"));
        assert_eq!(upload.response_format.as_deref(), Some("json"));
        assert_eq!(&upload.file[..4], b"RIFF");
    }
}
