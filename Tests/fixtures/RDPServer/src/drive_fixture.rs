//! Loopback-only server peer. Read/write probe.txt and enumerate the fixture's
//! nested directory twice on one handle in the explicitly announced test share.
use ironrdp_core::impl_as_any;
use ironrdp_pdu::{PduResult, gcc::ChannelName};
use ironrdp_svc::{SvcMessage, SvcProcessor, SvcServerProcessor};
use std::{fs, path::PathBuf};
#[derive(Debug, Default)]
pub(crate) struct Drive {
    handle: u32,
    current: Option<u32>,
}
impl_as_any!(Drive);
impl SvcServerProcessor for Drive {}
fn u32at(data: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(data[at..at + 4].try_into().unwrap())
}
fn fixture(name: &str) -> PathBuf {
    PathBuf::from(std::env::args_os().nth(1).unwrap()).join(name)
}
fn msg(header: &[u8; 4], fields: &[u32], payload: &[u8]) -> SvcMessage {
    let mut msg = header.to_vec();
    for field in fields {
        msg.extend(field.to_le_bytes());
    }
    msg.extend(payload);
    SvcMessage::from(msg)
}
fn query(id: u32, handle: u32, step: u32, mask: &str) -> SvcMessage {
    let path: Vec<_> = mask.encode_utf16().flat_map(u16::to_le_bytes).collect();
    let mut payload = vec![u8::from(!path.is_empty())];
    payload.extend((path.len() as u32).to_le_bytes());
    payload.resize(28, 0);
    payload.extend(path);
    // IRP_MJ_DIRECTORY_CONTROL, IRP_MN_QUERY_DIRECTORY, FileNamesInformation.
    msg(b"rDRI", &[id, handle, step, 12, 1, 12], &payload)
}
impl SvcProcessor for Drive {
    fn channel_name(&self) -> ChannelName {
        ChannelName::from_static(b"rdpdr\0\0\0")
    }
    fn start(&mut self) -> PduResult<Vec<SvcMessage>> {
        Ok(vec![msg(b"rDnI", &[0xc0001, 123], &[])])
    }
    fn process(&mut self, d: &[u8]) -> PduResult<Vec<SvcMessage>> {
        // MS-RDPEFS core packets start with "rD" and the little-endian
        // packet ID. Offer general and drive v2 capabilities, then log on.
        match &d[..4] {
            b"rDNC" => Ok(vec![
                msg(
                    b"rDPS",
                    &[
                        2, 0x2c0001, 2, 0, 0, 0xc0001, 0xffff, 0, 7, 0, 0, 0, 0x80004, 2,
                    ],
                    &[],
                ),
                msg(b"rDCC", &[0xc0001, 123], &[]),
                msg(b"rDLU", &[], &[]),
            ]),
            b"rDAD" if u32at(d, 4) == 1 => {
                assert!(self.current.is_none());
                assert_eq!(u32at(d, 8), 8);
                let id = u32at(d, 12);
                assert_eq!(&d[28..], b"Shared\0");
                if fs::remove_file(fixture("drive-deny")).is_ok() {
                    return Ok(vec![msg(b"rDrd", &[id, 0xc0000022], &[])]);
                }
                self.current = Some(id);
                let path: Vec<u8> = "\\probe.txt\0"
                    .encode_utf16()
                    .flat_map(u16::to_le_bytes)
                    .collect();
                Ok(vec![
                    msg(b"rDrd", &[id, 0], &[]),
                    msg(
                        b"rDRI",
                        &[
                            id,
                            0,
                            1,
                            0,
                            0,
                            0xc0000000,
                            0,
                            0,
                            0,
                            7,
                            1,
                            0x40,
                            path.len() as u32,
                        ],
                        &path,
                    ),
                ])
            }
            b"rDMD" => {
                if let Some(id) = self.current.take() {
                    assert_eq!(u32at(d, 8), id);
                }
                fs::write(fixture("drive-removed"), b"yes").unwrap();
                Ok(vec![])
            }
            b"rDCI" => {
                let id = u32at(d, 4);
                assert_eq!(self.current, Some(id));
                // Completion IDs 1..4 correspond to create, read, write, close.
                let step = u32at(d, 8);
                let expected_status = if matches!(step, 8 | 11) {
                    0x80000006
                } else {
                    0
                };
                assert_eq!(
                    u32at(d, 12),
                    expected_status,
                    "server I/O completion {step}"
                );
                match step {
                    1 => {
                        self.handle = u32at(d, 16);
                        Ok(vec![msg(
                            b"rDRI",
                            &[id, self.handle, 2, 3, 0, 64, 0, 0, 0, 0, 0, 0, 0],
                            &[],
                        )])
                    }
                    2 => {
                        assert_eq!(u32at(d, 16) as usize, d.len() - 20);
                        fs::write(fixture("drive-read"), &d[20..]).unwrap();
                        Ok(vec![msg(
                            b"rDRI",
                            &[id, self.handle, 3, 4, 0, 8, 0, 0, 0, 0, 0, 0, 0],
                            b"from-rdp",
                        )])
                    }
                    3 => {
                        assert_eq!(u32at(d, 16), 8);
                        Ok(vec![msg(
                            b"rDRI",
                            &[id, self.handle, 4, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0],
                            &[],
                        )])
                    }
                    4 => {
                        let path: Vec<_> = "\\资料\0"
                            .encode_utf16()
                            .flat_map(u16::to_le_bytes)
                            .collect();
                        // Open an existing directory without FILE_DIRECTORY_FILE.
                        Ok(vec![msg(
                            b"rDRI",
                            &[
                                id,
                                0,
                                5,
                                0,
                                0,
                                0x100081,
                                0,
                                0,
                                0,
                                7,
                                1,
                                0x20,
                                path.len() as u32,
                            ],
                            &path,
                        )])
                    }
                    5 => {
                        self.handle = u32at(d, 16);
                        Ok(vec![query(id, self.handle, 6, "*\0")])
                    }
                    6 | 7 | 9 | 10 => {
                        let name = if matches!(step, 6 | 9) {
                            "a.txt"
                        } else {
                            "b 文档.txt"
                        };
                        let bytes: Vec<_> =
                            name.encode_utf16().flat_map(u16::to_le_bytes).collect();
                        assert_eq!(u32at(d, 28) as usize, bytes.len());
                        assert_eq!(d[32..], bytes);
                        Ok(vec![query(id, self.handle, step + 1, "")])
                    }
                    8 => Ok(vec![query(id, self.handle, 9, "\\资料\\<\"*\0")]),
                    11 => Ok(vec![msg(
                        b"rDRI",
                        &[id, self.handle, 12, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0],
                        &[],
                    )]),
                    12 => {
                        fs::write(fixture("drive-close"), b"yes").unwrap();
                        Ok(vec![])
                    }
                    _ => panic!("bad step"),
                }
            }
            _ => Ok(vec![]),
        }
    }
}

// Windows expects RDPSND to be negotiated alongside RDPDR. No sound data.
#[derive(Debug)]
pub(crate) struct Sound;
impl_as_any!(Sound);
impl SvcServerProcessor for Sound {}
impl SvcProcessor for Sound {
    fn channel_name(&self) -> ChannelName {
        ChannelName::from_static(b"rdpsnd\0\0")
    }
    fn start(&mut self) -> PduResult<Vec<SvcMessage>> {
        fs::write(fixture("rdpsnd-negotiated"), b"yes").unwrap();
        Ok(vec![])
    }
    fn process(&mut self, _: &[u8]) -> PduResult<Vec<SvcMessage>> {
        Ok(vec![])
    }
}
