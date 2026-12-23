#!/usr/env python3
# Copyright 2023 ETH Zurich and University of Bologna.
# Solderpad Hardware License, Version 0.51, see LICENSE for details.
# SPDX-License-Identifier: SHL-0.51

# Authors:
# - Thomas Benz <tbenz@iis.ee.ethz.ch>

""" MARIO frontend interaction"""
import sys
import math
from mako.template import Template

NUM_PROT_BITS = 3

# Width of a register of the register files: the fields of up to 32 bits take
# one register (<name>_low), the wider ones two (<name>_low, <name>_high).
REG_BITS = 32

# Offset of the first transfer register; each field has 8 bytes from there,
# the low register then the high one, whatever its width.
FIELDS_BASE = 0xD0

# Widths a platform file (src/frontend/reg/cfg/<platform>.hjson) can set for a
# frontend, and their limits; None: the word of the frontend (reg32_*: 32).
WIDTH_KEYS = {
    'length_bits': (1, 64, None),
    'reps_bits':   (1, 64, None),
    'addr_bits':   (1, 64, None),
    'stride_bits': (1, 64, None),
    'user_bits':   (0, 64, 64),
    # bits of the user field held by user_low, from bit 0; user_high holds the
    # rest, above them (at most 32 bits)
    'user_low_bits': (1, 32, 32),
    # registers of each of status, next_id and done_id: one per stream, the
    # streams of the instance at most; the user registers follow them
    'stream_regs': (1, 16, 2),
}

# Offset of the first status register; status, next_id and done_id follow
# each other, stream_regs registers each, then user_high and user_low. With 16
# stream registers user_low ends right below FIELDS_BASE.
STATUS_BASE = 0x04


def user_offsets(stream_regs: int) -> tuple:
    """Offsets of user_high and user_low after stream_regs registers of each of
    status, next_id and done_id: 0x1C and 0x20 with 2, 0xC4 and 0xC8 with 16"""
    high = STATUS_BASE + 3 * 4 * stream_regs
    return high, high + 4


def read_fe_cfg(cfg_file: str) -> dict:
    """Read a platform file of the register files: frontend ID -> widths"""
    if not cfg_file:
        return {}
    import hjson  # pylint: disable=import-outside-toplevel
    with open(cfg_file, 'r', encoding='utf-8') as cfg:
        content = hjson.load(cfg)
    for fe_id, widths in content.items():
        for key in widths:
            if key not in WIDTH_KEYS:
                print(f'{cfg_file}: {fe_id}: unknown key {key}, expected one of '
                      f'{", ".join(WIDTH_KEYS)}', file=sys.stderr)
                sys.exit(-1)
    return content


def fe_widths(fe_id: str, word: str, fe_cfg: dict) -> dict:
    """The widths of the register file fe_id: the platform file, else the defaults"""
    given = fe_cfg.get(fe_id, {})
    widths = {}
    for key, (low, high, default) in WIDTH_KEYS.items():
        value = int(given.get(key, int(word) if default is None else default))
        if not low <= value <= high:
            print(f'{fe_id}: {key} = {value}, expected {low} to {high}', file=sys.stderr)
            sys.exit(-1)
        widths[key] = value
    # user_low holds the low user_low_bits of the user field, user_high the rest
    widths['user_low_bits'] = min(widths['user_low_bits'], widths['user_bits'])
    if widths['user_bits'] - widths['user_low_bits'] > REG_BITS:
        print(f'{fe_id}: user_bits = {widths["user_bits"]} with user_low_bits = '
              f'{widths["user_low_bits"]} leaves more than {REG_BITS} bits to user_high',
              file=sys.stderr)
        sys.exit(-1)
    return widths


def render_register(content: dict):
    """Render a register"""
    return '''    {{ name: "{name:}"
      desc: "{desc:}",
      swaccess: "rw",
      hwaccess: "hro",
      fields: [
        {{ bits: "{bits:}",
          name: "{name:}",
          desc: "{desc:}",
          resval: "0"
        }}
      ]
    }},
'''.format(**content)


def render_field(name: str, desc: str, width: int, offset: int) -> str:
    """Render the registers of a field of width bits at offset: low, and high above 32 bits"""
    regs = f'    {{ skipto: "{hex(offset)}" }},\n'
    low = min(width, REG_BITS)
    note = f' (bits {low-1}:0)' if low < REG_BITS else ''
    regs += render_register({'name': f'{name}_low', 'desc': f'Low {desc}{note}',
        'bits': f'{low-1}:0'})
    if width > REG_BITS:
        high = width - REG_BITS
        note = f' (bits {high-1}:0)' if high < REG_BITS else ''
        regs += render_register({'name': f'{name}_high', 'desc': f'High {desc}{note}',
            'bits': f'{high-1}:0'})
    return regs


def render_user(width: int, low: int, stream_regs: int) -> str:
    """Render the user registers: none, low, or high and low. user_low holds bits
    low-1:0 of the user field, user_high bits width-1:low"""
    high_offset, low_offset = user_offsets(stream_regs)
    regs = ''
    if width > low:
        regs += render_register({'name': 'user_high',
            'desc': f'User field, bits {width-1}:{low}', 'bits': f'{width-low-1}:0'})
    if width > 0:
        regs = f'    {{ skipto: "{hex(high_offset)}" }},\n' + regs if regs else regs
        regs += f'    {{ skipto: "{hex(low_offset)}" }},\n'
        regs += render_register({'name': 'user_low', 'desc': f'User field, bits {low-1}:0',
            'bits': f'{low-1}:0'})
    return regs


def fe_fields(num_dims: int) -> list:
    """The fields of a register file of num_dims dimensions: (name, description, width key)"""
    fields = [('dst_addr', 'destination address', 'addr_bits'),
              ('src_addr', 'source address', 'addr_bits'),
              ('length', 'transfer length in byte', 'length_bits')]
    for d in range(2, num_dims + 1):
        fields += [(f'dst_stride_{d}', f'destination stride dimension {d}', 'stride_bits'),
                   (f'src_stride_{d}', f'source stride dimension {d}', 'stride_bits'),
                   (f'reps_{d}', f'number of repetitions dimension {d}', 'reps_bits')]
    return fields


def render_param(content: dict):
    """Render a parameter"""
    return '''    {{ name: "{name:}",
      desc: "{desc:}",
      type: "int",
      default: "{value:}"
    }}'''.format(**content)


def render_reg_hjson(fe_ids: dict, tpl_file: str, fe_cfg: dict) -> str:
    """Generate register hjson"""
    reg_hjson_rendered = ''

    with open(tpl_file, 'r', encoding='utf-8') as templ_file:
        reg_hjson_tpl = templ_file.read()

    # render for every is
    for fe_id in fe_ids:

        word, dims = fe_ids[fe_id]
        if word not in ('32', '64'):
            print(f'Unsupported bit width: {word}', file=sys.stderr)
            sys.exit(-1)
        widths = fe_widths(fe_id, word, fe_cfg)

        # transfer registers: 8 bytes per field from FIELDS_BASE
        regs = ''
        for i, (name, desc, key) in enumerate(fe_fields(int(dims))):
            regs += render_field(name, desc, widths[key], FIELDS_BASE + 8 * i)
        regs = regs[:-2]

        # render params
        params = render_param({'name': 'num_dims', 'desc': 'Number of dimensions available',
            'value': dims})

        # number of bits required to characterize dimension
        if int(dims) > 1:
            num_dim_bits = int(math.log2(int(dims) - 1))
        else:
            num_dim_bits = 0

        # assemble context
        context = {
            'identifier': fe_id,
            'params': params,
            'user_registers': render_user(widths['user_bits'], widths['user_low_bits'],
                                          widths['stream_regs']),
            'stream_regs': widths['stream_regs'],
            'registers': regs,
            'dim_range': f'{10+num_dim_bits}:10',
            'src_prot_range': f'{10+num_dim_bits+NUM_PROT_BITS}:{10+num_dim_bits+1}',
            'dst_prot_range': f'{10+num_dim_bits+2*NUM_PROT_BITS}:{10+num_dim_bits+NUM_PROT_BITS+1}'
        }

        # render
        reg_hjson_rendered += Template(reg_hjson_tpl).render(**context)

    return reg_hjson_rendered


def render_reg_top(fe_ids: dict, tpl_file: str, fe_cfg: dict) -> str:
    """Generate register top"""
    reg_top_rendered = ''

    with open(tpl_file, 'r', encoding='utf-8') as templ_file:
        reg_top_tpl = templ_file.read()

    # render for every is
    for fe_id in fe_ids:

        word, dims = fe_ids[fe_id]
        widths = fe_widths(fe_id, word, fe_cfg)

        if dims == '1':
            sep = '.'
        else:
            sep = '.burst_req.'

        def value(name: str, key: str) -> str:
            """The value of a field: its low register, below its high one if any"""
            low = f'dma_reg2hw[i].{name}_low.q'
            # the user field splits at user_low_bits, the others at 32 bits
            split = widths['user_low_bits'] if key == 'user_bits' else REG_BITS
            if widths[key] > split:
                return f'{{dma_reg2hw[i].{name}_high.q, {low}}}'
            return low

        # assemble context
        context = {
            'identifier': fe_id,
            'num_dim': int(dims),
            'sep': sep,
            'widths': widths,
            'value': value
        }

        # render
        reg_top_rendered += Template(reg_top_tpl).render(**context)

    return reg_top_rendered
