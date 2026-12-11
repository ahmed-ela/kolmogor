//! One origin, one challenge and one CTAP exchange. No browser storage or credentials on disk.
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use serde::Deserialize;
use serde_cbor_2::{Value as C, from_slice, to_vec};
use serde_json::{Value as J, json};
use sha2::{Digest, Sha256};
use url::{Host, Url};

type Result<T> = std::result::Result<T, &'static str>;
pub(crate) const BAD: &str = "DataError";
pub(crate) const SECURITY: &str = "SecurityError";
pub(crate) const UNSUPPORTED: &str = "NotSupportedError";
pub(crate) const DENIED: &str = "NotAllowedError";

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Input {
    origin: String,
    operation: String,
    public_key: J,
}

pub struct Ceremony {
    pub rp: String,
    pub create: bool,
    pub command: Vec<u8>,
    client: String,
    ids: Vec<Vec<u8>>,
    props: bool,
}

fn domain(origin: &str, claimed: Option<&J>) -> Result<String> {
    let url = Url::parse(origin).map_err(|_| SECURITY)?;
    if url.scheme() != "https" || url.origin().ascii_serialization() != origin {
        return Err(SECURITY);
    }
    let Some(Host::Domain(host)) = url.host() else {
        return Err(SECURITY);
    };
    let rp = match claimed {
        None => host,
        Some(v) => v.as_str().ok_or(SECURITY)?,
    }
    .to_ascii_lowercase();
    let valid = |s: &str| {
        s.len() <= 253
            && s.split('.').all(|l| {
                (1..=63).contains(&l.len())
                    && !l.starts_with('-')
                    && !l.ends_with('-')
                    && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            })
    };
    if !valid(host)
        || !valid(&rp)
        || psl::domain_str(&rp).is_none()
        || (host != rp && !host.ends_with(&format!(".{rp}")))
    {
        return Err(SECURITY);
    }
    Ok(rp)
}

pub(crate) fn bytes(v: &J, max: usize) -> Result<Vec<u8>> {
    let out = B64.decode(v.as_str().ok_or(BAD)?).map_err(|_| BAD)?;
    if out.is_empty() || out.len() > max {
        return Err(BAD);
    }
    Ok(out)
}
pub(crate) fn text(v: &str) -> C {
    C::Text(v.to_owned())
}
pub(crate) fn int(v: i128) -> C {
    C::Integer(v)
}
pub(crate) fn map<const N: usize>(parts: [(C, C); N]) -> C {
    C::Map(parts.into_iter().collect())
}
pub(crate) fn field<'a>(v: &'a C, key: &C) -> Option<&'a C> {
    if let C::Map(m) = v { m.get(key) } else { None }
}
pub(crate) fn blob(v: Option<&C>, max: usize) -> Result<&[u8]> {
    match v {
        Some(C::Bytes(b)) if (1..=max).contains(&b.len()) => Ok(b),
        _ => Err(DENIED),
    }
}

impl Ceremony {
    pub fn parse(line: &str) -> Result<Self> {
        if line.len() > 65536 {
            return Err(BAD);
        }
        let Input {
            origin,
            operation,
            public_key: pk,
        } = serde_json::from_str(line).map_err(|_| BAD)?;
        let create = match operation.as_str() {
            "get" => false,
            "create" => true,
            _ => return Err(BAD),
        };
        let rp = domain(
            &origin,
            if create {
                pk["rp"].get("id")
            } else {
                pk.get("rpId")
            },
        )?;
        let challenge = bytes(&pk["challenge"], 1024)?;
        if challenge.len() < 16 {
            return Err(BAD);
        }
        let challenge = B64.encode(challenge);
        // All interpolated values have been canonicalized and validated as ASCII above.
        let client = format!(
            r#"{{"type":"webauthn.{operation}","challenge":"{challenge}","origin":"{origin}","crossOrigin":false}}"#
        );
        let hash = C::Bytes(Sha256::digest(client.as_bytes()).to_vec());
        let ext = &pk["extensions"];
        if ext.get("payment").is_some()
            || ext["enforceCredentialProtectionPolicy"] == true
            || ext["largeBlob"]["support"] == "required"
            || ext.get("appid").is_some()
            || ext.get("appidExclude").is_some()
            || ext.get("prf").is_some()
            || pk["attestation"] == "enterprise"
            || pk["authenticatorSelection"]["authenticatorAttachment"] == "platform"
        {
            return Err(UNSUPPORTED);
        }
        let ids: Vec<Vec<u8>> = match pk.get(if create {
            "excludeCredentials"
        } else {
            "allowCredentials"
        }) {
            None => vec![],
            Some(J::Array(items)) if items.len() <= 64 => items
                .iter()
                .map(|v| {
                    if v["type"] != "public-key" {
                        return Err(UNSUPPORTED);
                    }
                    bytes(&v["id"], 1023)
                })
                .collect::<Result<_>>()?,
            _ => return Err(BAD),
        };
        let mut command = vec![if create { 1 } else { 2 }];
        let mut params = if create {
            if !pk["pubKeyCredParams"]
                .as_array()
                .ok_or(BAD)?
                .iter()
                .any(|p| p["type"] == "public-key" && p["alg"] == -7)
            {
                return Err(UNSUPPORTED);
            }
            let user = &pk["user"];
            let label = |k: &str| -> Result<C> {
                let s = user[k].as_str().ok_or(BAD)?;
                if s.len() > 256 || s.chars().any(char::is_control) {
                    return Err(BAD);
                }
                Ok(text(s))
            };
            // Never display a caller-supplied relying party name in place of the verified RP.
            map([
                (int(1), hash),
                (
                    int(2),
                    map([(text("id"), text(&rp)), (text("name"), text(&rp))]),
                ),
                (
                    int(3),
                    map([
                        (text("id"), C::Bytes(bytes(&user["id"], 64)?)),
                        (text("name"), label("name")?),
                        (text("displayName"), label("displayName")?),
                    ]),
                ),
                (
                    int(4),
                    C::Array(vec![map([
                        (text("alg"), int(-7)),
                        (text("type"), text("public-key")),
                    ])]),
                ),
                (
                    int(7),
                    map([(text("rk"), C::Bool(true)), (text("uv"), C::Bool(true))]),
                ),
            ])
        } else {
            map([
                (int(1), text(&rp)),
                (int(2), hash),
                (int(5), map([(text("uv"), C::Bool(true))])),
            ])
        };
        if !ids.is_empty()
            && let C::Map(m) = &mut params
        {
            m.insert(
                int(if create { 5 } else { 3 }),
                C::Array(
                    ids.iter()
                        .map(|id| {
                            map([
                                (text("id"), C::Bytes(id.clone())),
                                (text("type"), text("public-key")),
                            ])
                        })
                        .collect(),
                ),
            );
        }
        command.extend(to_vec(&params).map_err(|_| BAD)?);
        if command.len() > 65535 {
            return Err(BAD);
        }
        Ok(Self {
            rp,
            create,
            command,
            client,
            ids,
            props: ext["credProps"] == true,
        })
    }

    pub fn response(&self, raw: &[u8]) -> Result<J> {
        if raw.len() > 65536 {
            return Err(DENIED);
        }
        let reply: C = from_slice(raw).map_err(|_| DENIED)?;
        let mut data = blob(field(&reply, &int(2)), 16384)?.to_vec();
        if data.len() < 37
            || data[..32] != Sha256::digest(self.rp.as_bytes())[..]
            || data[32] & 5 != 5
            || (data[32] & 0x40 != 0) != self.create
            || (data[32] & 0x18 == 0x10)
        {
            return Err(DENIED);
        }
        let client = B64.encode(&self.client);
        let mut extensions = json!({});
        let (id, response) = if self.create {
            if data.len() < 55 || data[32] & 0x80 != 0 {
                return Err(DENIED);
            }
            let n = u16::from_be_bytes([data[53], data[54]]) as usize;
            if !(1..=1023).contains(&n) || data.len() <= 55 + n {
                return Err(DENIED);
            }
            let id = data[55..55 + n].to_vec();
            if self.ids.contains(&id) {
                return Err("InvalidStateError");
            }
            let key: C = from_slice(&data[55 + n..]).map_err(|_| DENIED)?;
            if field(&key, &int(1)) != Some(&int(2))
                || field(&key, &int(3)) != Some(&int(-7))
                || field(&key, &int(-1)) != Some(&int(1))
            {
                return Err(DENIED);
            }
            let mut spki = vec![
                0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06,
                0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04,
            ];
            for index in [-2, -3] {
                let coordinate = blob(field(&key, &int(index)), 32)?;
                if coordinate.len() != 32 {
                    return Err(DENIED);
                }
                spki.extend(coordinate);
            }
            data[37..53].fill(0);
            let att = map([
                (text("fmt"), text("none")),
                (text("attStmt"), map([])),
                (text("authData"), C::Bytes(data.clone())),
            ]);
            if self.props {
                extensions = json!({"credProps":{"rk":true}});
            }
            (
                id,
                json!({"clientDataJSON":client,"attestationObject":B64.encode(to_vec(&att).map_err(|_| DENIED)?),
                "authenticatorData":B64.encode(data),"publicKey":B64.encode(spki),"publicKeyAlgorithm":-7,"transports":["hybrid"]}),
            )
        } else {
            let id = match field(&reply, &int(1)) {
                Some(desc) if field(desc, &text("type")) == Some(&text("public-key")) => {
                    blob(field(desc, &text("id")), 1023)?.to_vec()
                }
                None if self.ids.len() == 1 => self.ids[0].clone(),
                _ => return Err(DENIED),
            };
            if !self.ids.is_empty() && !self.ids.contains(&id) {
                return Err(DENIED);
            }
            let user = match field(&reply, &int(4)) {
                Some(user) => Some(B64.encode(blob(field(user, &text("id")), 64)?)),
                None if !self.ids.is_empty() => None,
                _ => return Err(DENIED),
            };
            (
                id,
                json!({"clientDataJSON":client,"authenticatorData":B64.encode(data),
                "signature":B64.encode(blob(field(&reply,&int(3)),4096)?),"userHandle":user}),
            )
        };
        let id = B64.encode(id);
        Ok(
            json!({"type":"public-key","authenticatorAttachment":"cross-platform","id":id,"rawId":id,
            "clientExtensionResults":extensions,"response":response}),
        )
    }
}
