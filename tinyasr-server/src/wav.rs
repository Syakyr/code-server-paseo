pub fn decode_pcm16_wav(bytes: &[u8]) -> Result<Vec<f32>, String> {
    if bytes.len() < 12 || &bytes[..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err("invalid WAV header".to_string());
    }

    let mut format = None;
    let mut data = None;
    let mut offset = 12usize;
    while offset + 8 <= bytes.len() {
        let id = &bytes[offset..offset + 4];
        let size = u32::from_le_bytes(bytes[offset + 4..offset + 8].try_into().unwrap()) as usize;
        let start = offset + 8;
        let end = start.checked_add(size).ok_or("WAV chunk is too large")?;
        if end > bytes.len() {
            return Err("truncated WAV chunk".to_string());
        }
        if id == b"fmt " {
            if size < 16 {
                return Err("WAV fmt chunk is too short".to_string());
            }
            format = Some((
                u16::from_le_bytes([bytes[start], bytes[start + 1]]),
                u16::from_le_bytes([bytes[start + 2], bytes[start + 3]]),
                u32::from_le_bytes(bytes[start + 4..start + 8].try_into().unwrap()),
                u16::from_le_bytes([bytes[start + 14], bytes[start + 15]]),
            ));
        } else if id == b"data" {
            data = Some(&bytes[start..end]);
        }
        offset = end.checked_add(size % 2).ok_or("WAV chunk is too large")?;
        if offset > bytes.len() {
            break;
        }
    }

    let (encoding, channels, sample_rate, bits) = format.ok_or("missing WAV fmt chunk")?;
    let data = data.ok_or("missing WAV data chunk")?;
    if encoding != 1 || bits != 16 {
        return Err(format!(
            "unsupported WAV encoding: format={encoding}, bits={bits}"
        ));
    }
    if channels == 0 || sample_rate == 0 {
        return Err("invalid WAV channel count or sample rate".to_string());
    }
    let frame_size = channels as usize * 2;
    if data.len() % frame_size != 0 {
        return Err("WAV PCM16 data is not frame-aligned".to_string());
    }

    let mut samples = Vec::with_capacity(data.len() / 2);
    for frame in data.chunks_exact(frame_size) {
        let mut sum = 0.0;
        for sample in frame.chunks_exact(2) {
            let value = i16::from_le_bytes([sample[0], sample[1]]);
            sum += value as f32 / 32768.0;
        }
        samples.push(sum / channels as f32);
    }
    if samples.is_empty() {
        return Err("audio file is too short".to_string());
    }
    if sample_rate != 16_000 {
        samples = resample(&samples, sample_rate, 16_000);
    }
    Ok(samples)
}

fn resample(input: &[f32], input_rate: u32, output_rate: u32) -> Vec<f32> {
    if input.len() == 1 {
        return input.to_vec();
    }
    let output_len =
        ((input.len() as u64 * output_rate as u64) / input_rate as u64).max(1) as usize;
    (0..output_len)
        .map(|index| {
            let position = index as f64 * input_rate as f64 / output_rate as f64;
            let left = (position.floor() as usize).min(input.len() - 1);
            let right = (left + 1).min(input.len() - 1);
            let fraction = (position - left as f64) as f32;
            input[left] + (input[right] - input[left]) * fraction
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::decode_pcm16_wav;

    fn wav(samples: &[i16], channels: u16, sample_rate: u32) -> Vec<u8> {
        let data_size = (samples.len() * 2) as u32;
        let mut bytes = Vec::new();
        bytes.extend_from_slice(b"RIFF");
        bytes.extend_from_slice(&(36 + data_size).to_le_bytes());
        bytes.extend_from_slice(b"WAVEfmt ");
        bytes.extend_from_slice(&16u32.to_le_bytes());
        bytes.extend_from_slice(&1u16.to_le_bytes());
        bytes.extend_from_slice(&channels.to_le_bytes());
        bytes.extend_from_slice(&sample_rate.to_le_bytes());
        bytes.extend_from_slice(&(sample_rate * channels as u32 * 2).to_le_bytes());
        bytes.extend_from_slice(&(channels * 2).to_le_bytes());
        bytes.extend_from_slice(&16u16.to_le_bytes());
        bytes.extend_from_slice(b"data");
        bytes.extend_from_slice(&data_size.to_le_bytes());
        for sample in samples {
            bytes.extend_from_slice(&sample.to_le_bytes());
        }
        bytes
    }

    #[test]
    fn decodes_mono_pcm16() {
        let decoded = decode_pcm16_wav(&wav(&[0, 16384, -32768], 1, 16_000)).unwrap();
        assert_eq!(decoded.len(), 3);
        assert!((decoded[1] - 0.5).abs() < 0.0001);
        assert_eq!(decoded[2], -1.0);
    }

    #[test]
    fn downmixes_and_resamples() {
        let decoded = decode_pcm16_wav(&wav(&[16384, 16384, -32768, -32768], 2, 8_000)).unwrap();
        assert_eq!(decoded.len(), 4);
        assert!((decoded[0] - 0.5).abs() < 0.0001);
        assert!((decoded[1] + 0.25).abs() < 0.0001);
        assert_eq!(decoded[3], -1.0);
    }

    #[test]
    fn rejects_non_pcm_audio() {
        let mut bytes = wav(&[1], 1, 16_000);
        bytes[20..22].copy_from_slice(&3u16.to_le_bytes());
        assert!(
            decode_pcm16_wav(&bytes)
                .unwrap_err()
                .contains("unsupported WAV encoding")
        );
    }
}
