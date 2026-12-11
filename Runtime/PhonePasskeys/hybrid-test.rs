// Compiled only by the development fixture. Never enable this feature for a shipping helper.
#[cfg(feature = "kolmogor-tests")]
pub fn fixture_roundtrip(command: &[u8], response: &[u8]) -> Result<String, WebauthnCError> {
    use self::{discovery::Eid, noise::CableNoise};
    let kind = match command.first() {
        Some(1) => CableRequestType::DiscoverableMakeCredential,
        Some(2) => CableRequestType::GetAssertion,
        _ => return Err(WebauthnCError::NotSupported),
    };
    let client = Discovery::new(kind)?;
    let qr = client.make_handshake()?.to_qr_url()?;
    let scanned = HandshakeV2::from_qr_url(&qr)?;
    let phone = scanned.to_discovery()?;
    let advertised = Eid::new(0, [1, 2, 3])?;
    let packet = phone.encrypt_advert(&advertised)?;
    assert!(Discovery::new(kind)?.decrypt_advert(&packet)?.is_none());
    let received = client.decrypt_advert(&packet)?.ok_or(WebauthnCError::NotSupported)?;
    let secret = client.derive_psk(&received)?;
    let (init, hello) = CableNoise::build_initiator(Some(client.local_identity), secret, None)?;
    let (mut mobile, answer) = CableNoise::build_responder(
        None, phone.derive_psk(&advertised)?, Some(&scanned.peer_identity), &hello)?;
    let mut desktop = init.process_response(&answer)?;
    let mut request = desktop.encrypt(&[&[1u8][..],command].concat())?;
    let len = mobile.decrypt(&mut request)?;
    let frame = framing::CableFrame::from_bytes(1,&request[..len]);
    assert_eq!(frame.data,command);
    frame.parse_request()?;
    let mut reply = mobile.encrypt(&[&[1u8, 0][..],response].concat())?;
    let mut replay = reply.clone();
    let len = desktop.decrypt(&mut reply)?;
    assert!(desktop.decrypt(&mut replay).is_err());
    assert_eq!(framing::CableFrame::from_bytes(1,&reply[..len]).data[1..],*response);
    Ok(qr)
}
