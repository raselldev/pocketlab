import sys
def leb(n):
    out=bytearray()
    while True:
        b=n&0x7f; n>>=7
        if n: out.append(b|0x80)
        else: out.append(b); return bytes(out)
def sleb(n):
    out=bytearray()
    while True:
        b=n&0x7f; n>>=7
        if (n==0 and not b&0x40) or (n==-1 and b&0x40): out.append(b); return bytes(out)
        out.append(b|0x80)
def vec(items): return leb(len(items))+b''.join(items)
def name(s): return leb(len(s))+s.encode()
def section(id,payload): return bytes([id])+leb(len(payload))+payload
def i32c(v): return b'\x41'+sleb(v)

def module(msg, loop=False):
    types=vec([b'\x60'+vec([b'\x7f']*4)+vec([b'\x7f']), b'\x60'+vec([])+vec([])])
    imports=vec([name("wasi_snapshot_preview1")+name("fd_write")+b'\x00'+leb(0)])
    funcs=vec([leb(1)])
    mem=vec([b'\x00'+leb(1)])
    exports=vec([name("memory")+b'\x02'+leb(0), name("_start")+b'\x00'+leb(1)])
    data=msg.encode()
    if loop:
        body=b'\x03\x40\x0c\x00\x0b'  # loop br 0 end
    else:
        body=(i32c(0)+i32c(16)+b'\x36\x02\x00' + i32c(4)+i32c(len(data))+b'\x36\x02\x00'
              + i32c(1)+i32c(0)+i32c(1)+i32c(8)+b'\x10'+leb(0)+b'\x1a')
    code_body=vec([])+body+b'\x0b'
    code=vec([leb(len(code_body))+code_body])
    datasec=vec([b'\x00'+i32c(16)+b'\x0b'+leb(len(data))+data])
    return (b'\x00asm\x01\x00\x00\x00'+section(1,types)+section(2,imports)+section(3,funcs)
            +section(5,mem)+section(7,exports)+section(10,code)+section(11,datasec))

def swift(nm, b):
    return f"    static let {nm}: [UInt8] = [{', '.join(hex(x) for x in b)}]\n"
print(swift("hello", module("Status: 201 Created\nContent-Type: text/plain\nX-Pocket: wasm\n\nhello wasm")))
print(swift("infiniteLoop", module("x", loop=True)))
