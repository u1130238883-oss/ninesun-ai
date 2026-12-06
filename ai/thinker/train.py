# -*- coding: utf-8 -*-
"""Train & distill ThinkerNet (think-f16-v2) — NineSun's 5-Head Neural Reasoning Brain.

Heads:
  1. StrategyHead (10 thinking modes):     M (512) + 1..3-gram hash bag (B=8192) -> H=128
  2. EvidenceHead (4 quality classes):     [uq, us, |uq-us|, uq*us] (2048) + 32 cross-features -> H=192
  3. StanceHead   (3 stance classes):      [uq, (u1+u2)/2, |u1-u2|, u1*u2] (2048) + 20 symmetric features -> H=192
  4. StepHead     (8 multi-label steps):   M (512) + 1..3-gram hash bag (B=4096) -> H=160 (sigmoid)
  5. CrisisHead   (2 safety classes):      u (512) + 12 crisis lexical features -> H=96

Supports multi-teacher diverse ensemble training, exact full-class soft KD distillation,
in-trajectory SWA, modality dropout, semantic Gaussian noise, analytic --gradcheck,
and unified f16 packing into thinker.bin + thinker.json.
"""
import argparse
import json
import os
import re
import sys
import time
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
from features import (
    STRAT_LABELS, STEP_LABELS, EVID_LABELS, STANCE_LABELS, CRISIS_LABELS,
    strat_features, unit_norm, evidence_lex_features, stance_pair_features, crisis_lex_features,
)


def ln_fwd(x, g, b, eps=1e-5):
    mu = x.mean(-1, keepdims=True)
    xc = x - mu
    var = (xc * xc).mean(-1, keepdims=True)
    inv = 1.0 / np.sqrt(var + eps)
    xn = xc * inv
    return xn * g + b, (xn, inv, g)


def ln_bwd(dy, cache):
    xn, inv, g = cache
    dg = (dy * xn).sum(0)
    db = dy.sum(0)
    dxn = dy * g
    dx = (dxn - dxn.mean(-1, keepdims=True) - xn * (dxn * xn).mean(-1, keepdims=True)) * inv
    return dx, dg, db


def silu_fwd(x):
    xc = np.clip(x, -30.0, 30.0)
    sig = np.where(x >= 0, 1.0 / (1.0 + np.exp(-xc)), np.exp(xc) / (1.0 + np.exp(xc)))
    return x * sig, (x, sig)


def silu_bwd(dy, cache):
    x, sig = cache
    return dy * (sig * (1.0 + x * (1.0 - sig)))


def sigmoid_np(x):
    xc = np.clip(x, -30.0, 30.0)
    return np.where(x >= 0, 1.0 / (1.0 + np.exp(-xc)), np.exp(xc) / (1.0 + np.exp(xc))).astype(x.dtype)


class StrategyModel:
    """Dual-branch LayerNorm + SiLU ResMLP (512-dim reader + hashed char n-grams)."""
    DENSE_KEYS = ["Wm", "bm", "gm", "lbm", "be", "ge", "lbe", "W2", "b2", "gh", "lbh", "P", "c"]
    PACK_ORDER = ["Wm", "bm", "gm", "lbm", "E", "be", "ge", "lbe", "W2", "b2", "gh", "lbh", "P", "c"]

    def __init__(self, K, H=128, B=8192, ENC=512, seed=1):
        rng = np.random.default_rng(seed)
        self.K, self.H, self.B, self.ENC = K, H, B, ENC
        self.Wm = (rng.standard_normal((ENC, H)) * np.sqrt(1.0 / ENC)).astype(np.float32)
        self.bm = np.zeros(H, np.float32)
        self.gm = np.ones(H, np.float32); self.lbm = np.zeros(H, np.float32)
        self.E = (rng.standard_normal((B, H)) * 0.04).astype(np.float32)
        self.be = np.zeros(H, np.float32)
        self.ge = np.ones(H, np.float32); self.lbe = np.zeros(H, np.float32)
        self.W2 = (rng.standard_normal((H, H)) * np.sqrt(1.0 / H)).astype(np.float32)
        self.b2 = np.zeros(H, np.float32)
        self.gh = np.ones(H, np.float32); self.lbh = np.zeros(H, np.float32)
        self.P = (rng.standard_normal((K, H)) * np.sqrt(1.0 / H)).astype(np.float32)
        self.c = np.zeros(K, np.float32)
        self.adam_m = {k: np.zeros_like(getattr(self, k)) for k in self.DENSE_KEYS}
        self.adam_v = {k: np.zeros_like(getattr(self, k)) for k in self.DENSE_KEYS}
        self.Eg = np.zeros(B, np.float32)
        self.step_t = 0

    def forward_eval(self, M, F):
        zm, _ = ln_fwd(M @ self.Wm + self.bm, self.gm, self.lbm)
        ze_raw = np.empty((len(F), self.H), np.float32)
        E = self.E
        for i, f in enumerate(F):
            ze_raw[i] = E[f].sum(0) * np.float32(1.0 / np.sqrt(len(f)))
        ze, _ = ln_fwd(ze_raw + self.be, self.ge, self.lbe)
        u, _ = silu_fwd(zm + ze)
        r, _ = silu_fwd(u @ self.W2 + self.b2)
        h, _ = ln_fwd(u + r, self.gh, self.lbh)
        return h @ self.P.T + self.c

    def train_step(self, M, F, y, lr, elr, wd, wd_e, ls, hdrop, mdrop_e, mdrop_m, m_noise, rng,
                   kd_probs=None, kd_alpha=0.0, kd_temp=1.5):
        bs = len(y)
        M_in = M
        if m_noise > 0:
            M_in = M + rng.standard_normal(M.shape).astype(np.float32) * np.float32(m_noise)
        zm, c_lnm = ln_fwd(M_in @ self.Wm + self.bm, self.gm, self.lbm)
        ze_raw = np.empty((bs, self.H), np.float32)
        E = self.E
        for i, f in enumerate(F):
            ze_raw[i] = E[f].sum(0) * np.float32(1.0 / np.sqrt(len(f)))
        ze, c_lne = ln_fwd(ze_raw + self.be, self.ge, self.lbe)

        r_m = rng.random(bs)
        mask_e = np.ones((bs, 1), np.float32)
        mask_m = np.ones((bs, 1), np.float32)
        if mdrop_e > 0:
            mask_e[r_m < mdrop_e] = 0.0
        if mdrop_m > 0:
            mask_m[(r_m >= mdrop_e) & (r_m < mdrop_e + mdrop_m)] = 0.0
        u, c_su = silu_fwd(zm * mask_m + ze * mask_e)
        if hdrop > 0:
            hk = (rng.random(u.shape) > hdrop).astype(np.float32) * np.float32(1.0 / (1.0 - hdrop))
            u_in = u * hk
        else:
            hk = None
            u_in = u
        r, c_sr = silu_fwd(u_in @ self.W2 + self.b2)
        h, c_lnh = ln_fwd(u + r, self.gh, self.lbh)
        lg = h @ self.P.T + self.c

        mx = lg.max(1, keepdims=True)
        ex = np.exp(lg - mx)
        p = ex / ex.sum(1, keepdims=True)
        d_ce = p - np.float32(ls / self.K)
        d_ce[np.arange(bs), y] -= np.float32(1.0 - ls)
        loss = float(-np.log(p[np.arange(bs), y] + 1e-12).mean())

        if kd_probs is not None and kd_alpha > 0:
            invT = np.float32(1.0 / kd_temp)
            lgt = lg * invT
            lgt -= lgt.max(1, keepdims=True)
            pt = np.exp(lgt); pt /= pt.sum(1, keepdims=True)
            d_kd = pt - kd_probs
            d = (np.float32(1.0 - kd_alpha) * d_ce + np.float32(kd_alpha * kd_temp) * d_kd) * np.float32(1.0 / bs)
        else:
            d = d_ce * np.float32(1.0 / bs)

        grads = {"P": d.T @ h, "c": d.sum(0)}
        dh_raw, grads["gh"], grads["lbh"] = ln_bwd(d @ self.P, c_lnh)
        dr_pre = silu_bwd(dh_raw, c_sr)
        grads["W2"] = u_in.T @ dr_pre
        grads["b2"] = dr_pre.sum(0)
        du_branch = dr_pre @ self.W2.T
        if hk is not None:
            du_branch *= hk
        dfused = silu_bwd(dh_raw + du_branch, c_su)
        dzm_raw, grads["gm"], grads["lbm"] = ln_bwd(dfused * mask_m, c_lnm)
        grads["Wm"] = M_in.T @ dzm_raw
        grads["bm"] = dzm_raw.sum(0)
        dze_raw, grads["ge"], grads["lbe"] = ln_bwd(dfused * mask_e, c_lne)
        grads["be"] = dze_raw.sum(0)

        self.step_t += 1
        bc1 = np.float32(1.0 - 0.9 ** self.step_t)
        bc2 = np.float32(1.0 - 0.999 ** self.step_t)
        no_wd = {"bm", "gm", "lbm", "be", "ge", "lbe", "b2", "gh", "lbh", "c"}
        lr32 = np.float32(lr); wd_mul = np.float32(1.0 - lr * wd)
        for k in self.DENSE_KEYS:
            g = grads[k]
            mk = self.adam_m[k]; vk = self.adam_v[k]
            mk *= 0.9; mk += np.float32(0.1) * g
            vk *= 0.999; vk += np.float32(0.001) * (g * g)
            np.maximum(vk, np.float32(1e-18), out=vk)
            pk = getattr(self, k)
            if k not in no_wd:
                pk *= wd_mul
            pk -= lr32 * (mk / bc1) / (np.sqrt(vk / bc2) + np.float32(1e-8))

        elr32 = np.float32(elr); ewd_mul = np.float32(1.0 - elr * wd_e)
        Eg = self.Eg
        for i, f in enumerate(F):
            gr = dze_raw[i] * np.float32(1.0 / np.sqrt(len(f)))
            g2 = np.float32((gr * gr).mean())
            Eg[f] = np.maximum(np.float32(0.99) * Eg[f] + np.float32(0.01) * g2, np.float32(1e-18))
            E[f] = E[f] * ewd_mul - (elr32 / np.sqrt(Eg[f] + np.float32(1e-8)))[:, None] * gr
        return loss

    def state_dict(self):
        return {k: getattr(self, k).copy() for k in self.PACK_ORDER}

    def load_state_dict(self, d):
        for k in self.PACK_ORDER:
            setattr(self, k, d[k].astype(np.float32).copy())


class StepModel(StrategyModel):
    """Multi-label StepPlanner sharing StrategyModel layout, trained with binary cross-entropy + binary KD."""

    def train_step(self, M, F, y_bin, lr, elr, wd, wd_e, ls, hdrop, mdrop_e, mdrop_m, m_noise, rng,
                   kd_probs=None, kd_alpha=0.0, kd_temp=2.0):
        bs = len(y_bin)
        M_in = M
        if m_noise > 0:
            M_in = M + rng.standard_normal(M.shape).astype(np.float32) * np.float32(m_noise)
        zm, c_lnm = ln_fwd(M_in @ self.Wm + self.bm, self.gm, self.lbm)
        ze_raw = np.empty((bs, self.H), np.float32)
        E = self.E
        for i, f in enumerate(F):
            ze_raw[i] = E[f].sum(0) * np.float32(1.0 / np.sqrt(len(f)))
        ze, c_lne = ln_fwd(ze_raw + self.be, self.ge, self.lbe)

        r_m = rng.random(bs)
        mask_e = np.ones((bs, 1), np.float32)
        mask_m = np.ones((bs, 1), np.float32)
        if mdrop_e > 0:
            mask_e[r_m < mdrop_e] = 0.0
        if mdrop_m > 0:
            mask_m[(r_m >= mdrop_e) & (r_m < mdrop_e + mdrop_m)] = 0.0
        u, c_su = silu_fwd(zm * mask_m + ze * mask_e)
        if hdrop > 0:
            hk = (rng.random(u.shape) > hdrop).astype(np.float32) * np.float32(1.0 / (1.0 - hdrop))
            u_in = u * hk
        else:
            hk = None
            u_in = u
        r, c_sr = silu_fwd(u_in @ self.W2 + self.b2)
        h, c_lnh = ln_fwd(u + r, self.gh, self.lbh)
        lg = h @ self.P.T + self.c

        y_tgt = y_bin * np.float32(1.0 - ls) + np.float32(0.5 * ls)
        p = sigmoid_np(lg)
        bce = np.maximum(lg, np.float32(0.0)) - lg * y_tgt + np.log1p(np.exp(-np.abs(lg)))
        loss = float(bce.mean())
        inv_k = np.float32(1.0 / self.K)
        d_bce = (p - y_tgt) * inv_k

        if kd_probs is not None and kd_alpha > 0:
            invT = np.float32(1.0 / kd_temp)
            pt = sigmoid_np(lg * invT)
            d_kd = (pt - kd_probs) * inv_k
            d = (np.float32(1.0 - kd_alpha) * d_bce + np.float32(kd_alpha * kd_temp) * d_kd) * np.float32(1.0 / bs)
        else:
            d = d_bce * np.float32(1.0 / bs)

        grads = {"P": d.T @ h, "c": d.sum(0)}
        dh_raw, grads["gh"], grads["lbh"] = ln_bwd(d @ self.P, c_lnh)
        dr_pre = silu_bwd(dh_raw, c_sr)
        grads["W2"] = u_in.T @ dr_pre
        grads["b2"] = dr_pre.sum(0)
        du_branch = dr_pre @ self.W2.T
        if hk is not None:
            du_branch *= hk
        dfused = silu_bwd(dh_raw + du_branch, c_su)
        dzm_raw, grads["gm"], grads["lbm"] = ln_bwd(dfused * mask_m, c_lnm)
        grads["Wm"] = M_in.T @ dzm_raw
        grads["bm"] = dzm_raw.sum(0)
        dze_raw, grads["ge"], grads["lbe"] = ln_bwd(dfused * mask_e, c_lne)
        grads["be"] = dze_raw.sum(0)

        self.step_t += 1
        bc1 = np.float32(1.0 - 0.9 ** self.step_t)
        bc2 = np.float32(1.0 - 0.999 ** self.step_t)
        no_wd = {"bm", "gm", "lbm", "be", "ge", "lbe", "b2", "gh", "lbh", "c"}
        lr32 = np.float32(lr); wd_mul = np.float32(1.0 - lr * wd)
        for k in self.DENSE_KEYS:
            g = grads[k]
            mk = self.adam_m[k]; vk = self.adam_v[k]
            mk *= 0.9; mk += np.float32(0.1) * g
            vk *= 0.999; vk += np.float32(0.001) * (g * g)
            np.maximum(vk, np.float32(1e-18), out=vk)
            pk = getattr(self, k)
            if k not in no_wd:
                pk *= wd_mul
            pk -= lr32 * (mk / bc1) / (np.sqrt(vk / bc2) + np.float32(1e-8))

        elr32 = np.float32(elr); ewd_mul = np.float32(1.0 - elr * wd_e)
        Eg = self.Eg
        for i, f in enumerate(F):
            gr = dze_raw[i] * np.float32(1.0 / np.sqrt(len(f)))
            g2 = np.float32((gr * gr).mean())
            Eg[f] = np.maximum(np.float32(0.99) * Eg[f] + np.float32(0.01) * g2, np.float32(1e-18))
            E[f] = E[f] * ewd_mul - (elr32 / np.sqrt(Eg[f] + np.float32(1e-8)))[:, None] * gr
        return loss


class CrossModel:
    """Dual-branch Cross-Interaction LayerNorm + SiLU ResMLP (semantic + lexical F_lex)."""
    PACK_ORDER = ["Ws", "bs", "gs", "lbs", "Wl", "bl", "gl", "lbl", "W2", "b2", "gh", "lbh", "P", "c"]

    def __init__(self, K, S_DIM=2048, L_DIM=32, H=160, seed=1):
        rng = np.random.default_rng(seed)
        self.K, self.S_DIM, self.L_DIM, self.H = K, S_DIM, L_DIM, H
        self.Ws = (rng.standard_normal((S_DIM, H)) * np.sqrt(1.0 / S_DIM)).astype(np.float32)
        self.bs = np.zeros(H, np.float32)
        self.gs = np.ones(H, np.float32); self.lbs = np.zeros(H, np.float32)
        self.Wl = (rng.standard_normal((L_DIM, H)) * np.sqrt(1.0 / max(L_DIM, 1))).astype(np.float32)
        self.bl = np.zeros(H, np.float32)
        self.gl = np.ones(H, np.float32); self.lbl = np.zeros(H, np.float32)
        self.W2 = (rng.standard_normal((H, H)) * np.sqrt(1.0 / H)).astype(np.float32)
        self.b2 = np.zeros(H, np.float32)
        self.gh = np.ones(H, np.float32); self.lbh = np.zeros(H, np.float32)
        self.P = (rng.standard_normal((K, H)) * np.sqrt(1.0 / H)).astype(np.float32)
        self.c = np.zeros(K, np.float32)
        self.adam_m = {k: np.zeros_like(getattr(self, k)) for k in self.PACK_ORDER}
        self.adam_v = {k: np.zeros_like(getattr(self, k)) for k in self.PACK_ORDER}
        self.step_t = 0

    def forward_eval(self, Xs, Xl):
        zs, _ = ln_fwd(Xs @ self.Ws + self.bs, self.gs, self.lbs)
        zl, _ = ln_fwd(Xl @ self.Wl + self.bl, self.gl, self.lbl)
        u, _ = silu_fwd(zs + zl)
        r, _ = silu_fwd(u @ self.W2 + self.b2)
        h, _ = ln_fwd(u + r, self.gh, self.lbh)
        return h @ self.P.T + self.c

    def train_step(self, Xs, Xl, y, lr, wd, ls, hdrop, mdrop_l, mdrop_s, m_noise, rng,
                   kd_probs=None, kd_alpha=0.0, kd_temp=1.5, class_weights=None):
        bs = len(y)
        Xs_in = Xs
        if m_noise > 0:
            Xs_in = Xs + rng.standard_normal(Xs.shape).astype(np.float32) * np.float32(m_noise)
        zs, c_lns = ln_fwd(Xs_in @ self.Ws + self.bs, self.gs, self.lbs)
        zl, c_lnl = ln_fwd(Xl @ self.Wl + self.bl, self.gl, self.lbl)

        r_m = rng.random(bs)
        mask_l = np.ones((bs, 1), np.float32)
        mask_s = np.ones((bs, 1), np.float32)
        if mdrop_l > 0:
            mask_l[r_m < mdrop_l] = 0.0
        if mdrop_s > 0:
            mask_s[(r_m >= mdrop_l) & (r_m < mdrop_l + mdrop_s)] = 0.0
        u, c_su = silu_fwd(zs * mask_s + zl * mask_l)
        if hdrop > 0:
            hk = (rng.random(u.shape) > hdrop).astype(np.float32) * np.float32(1.0 / (1.0 - hdrop))
            u_in = u * hk
        else:
            hk = None
            u_in = u
        r, c_sr = silu_fwd(u_in @ self.W2 + self.b2)
        h, c_lnh = ln_fwd(u + r, self.gh, self.lbh)
        lg = h @ self.P.T + self.c

        mx = lg.max(1, keepdims=True)
        ex = np.exp(lg - mx)
        p = ex / ex.sum(1, keepdims=True)
        d_ce = p - np.float32(ls / self.K)
        d_ce[np.arange(bs), y] -= np.float32(1.0 - ls)
        if class_weights is not None:
            w_b = class_weights[y].astype(np.float32)
            d_ce *= w_b[:, None]
            loss = float(-(w_b * np.log(p[np.arange(bs), y] + 1e-12)).mean())
        else:
            loss = float(-np.log(p[np.arange(bs), y] + 1e-12).mean())

        if kd_probs is not None and kd_alpha > 0:
            invT = np.float32(1.0 / kd_temp)
            lgt = lg * invT
            lgt -= lgt.max(1, keepdims=True)
            pt = np.exp(lgt); pt /= pt.sum(1, keepdims=True)
            d_kd = pt - kd_probs
            d = (np.float32(1.0 - kd_alpha) * d_ce + np.float32(kd_alpha * kd_temp) * d_kd) * np.float32(1.0 / bs)
        else:
            d = d_ce * np.float32(1.0 / bs)

        grads = {"P": d.T @ h, "c": d.sum(0)}
        dh_raw, grads["gh"], grads["lbh"] = ln_bwd(d @ self.P, c_lnh)
        dr_pre = silu_bwd(dh_raw, c_sr)
        grads["W2"] = u_in.T @ dr_pre
        grads["b2"] = dr_pre.sum(0)
        du_branch = dr_pre @ self.W2.T
        if hk is not None:
            du_branch *= hk
        dfused = silu_bwd(dh_raw + du_branch, c_su)
        dzs_raw, grads["gs"], grads["lbs"] = ln_bwd(dfused * mask_s, c_lns)
        grads["Ws"] = Xs_in.T @ dzs_raw
        grads["bs"] = dzs_raw.sum(0)
        dzl_raw, grads["gl"], grads["lbl"] = ln_bwd(dfused * mask_l, c_lnl)
        grads["Wl"] = Xl.T @ dzl_raw
        grads["bl"] = dzl_raw.sum(0)

        self.step_t += 1
        bc1 = np.float32(1.0 - 0.9 ** self.step_t)
        bc2 = np.float32(1.0 - 0.999 ** self.step_t)
        no_wd = {"bs", "gs", "lbs", "bl", "gl", "lbl", "b2", "gh", "lbh", "c"}
        lr32 = np.float32(lr); wd_mul = np.float32(1.0 - lr * wd)
        for k in self.PACK_ORDER:
            g = grads[k]
            mk = self.adam_m[k]; vk = self.adam_v[k]
            mk *= 0.9; mk += np.float32(0.1) * g
            vk *= 0.999; vk += np.float32(0.001) * (g * g)
            np.maximum(vk, np.float32(1e-18), out=vk)
            pk = getattr(self, k)
            if k not in no_wd:
                pk *= wd_mul
            pk -= lr32 * (mk / bc1) / (np.sqrt(vk / bc2) + np.float32(1e-8))
        return loss

    def state_dict(self):
        return {k: getattr(self, k).copy() for k in self.PACK_ORDER}

    def load_state_dict(self, d):
        for k in self.PACK_ORDER:
            setattr(self, k, d[k].astype(np.float32).copy())


def gradcheck():
    rng = np.random.default_rng(7)
    # 1. CrossModel (weighted CE + LS) — covers Evidence (32), Stance (20), Crisis (12)
    m = CrossModel(K=4, S_DIM=12, L_DIM=5, H=8, seed=3)
    for k in m.PACK_ORDER:
        setattr(m, k, getattr(m, k).astype(np.float64))
    Xs = rng.standard_normal((5, 12))
    Xl = rng.standard_normal((5, 5))
    y = np.array([0, 2, 1, 3, 0])
    cw = np.array([1.2, 0.9, 1.5, 1.0], dtype=np.float64)
    ls = 0.04

    def loss_fn_cross():
        zs, _ = ln_fwd(Xs @ m.Ws + m.bs, m.gs, m.lbs)
        zl, _ = ln_fwd(Xl @ m.Wl + m.bl, m.gl, m.lbl)
        u, _ = silu_fwd(zs + zl)
        r, _ = silu_fwd(u @ m.W2 + m.b2)
        h, _ = ln_fwd(u + r, m.gh, m.lbh)
        lg = h @ m.P.T + m.c
        lg -= lg.max(1, keepdims=True)
        p = np.exp(lg); p /= p.sum(1, keepdims=True)
        wb = cw[y]
        return float(-(wb * ((1 - ls) * np.log(p[np.arange(5), y] + 1e-12) + ls * np.log(p + 1e-12).mean(1))).mean())

    zs, c_lns = ln_fwd(Xs @ m.Ws + m.bs, m.gs, m.lbs)
    zl, c_lnl = ln_fwd(Xl @ m.Wl + m.bl, m.gl, m.lbl)
    u, c_su = silu_fwd(zs + zl)
    r, c_sr = silu_fwd(u @ m.W2 + m.b2)
    h, c_lnh = ln_fwd(u + r, m.gh, m.lbh)
    lg = h @ m.P.T + m.c; lg -= lg.max(1, keepdims=True)
    p = np.exp(lg); p /= p.sum(1, keepdims=True)
    d = (p - ls / 4.0); d[np.arange(5), y] -= (1.0 - ls)
    d *= cw[y, None]; d /= 5.0
    grads = {"P": d.T @ h, "c": d.sum(0)}
    dh_raw, grads["gh"], grads["lbh"] = ln_bwd(d @ m.P, c_lnh)
    dr_pre = silu_bwd(dh_raw, c_sr)
    grads["W2"] = u.T @ dr_pre; grads["b2"] = dr_pre.sum(0)
    dfused = silu_bwd(dh_raw + dr_pre @ m.W2.T, c_su)
    dzs, grads["gs"], grads["lbs"] = ln_bwd(dfused, c_lns)
    grads["Ws"] = Xs.T @ dzs; grads["bs"] = dzs.sum(0)
    dzl, grads["gl"], grads["lbl"] = ln_bwd(dfused, c_lnl)
    grads["Wl"] = Xl.T @ dzl; grads["bl"] = dzl.sum(0)

    eps = 1e-6
    worst_c = 0.0
    for k in m.PACK_ORDER:
        arr = getattr(m, k)
        for idx in range(min(arr.size, 6)):
            flat = arr.ravel()
            old = flat[idx]
            flat[idx] = old + eps; l1 = loss_fn_cross()
            flat[idx] = old - eps; l2 = loss_fn_cross()
            flat[idx] = old
            num = (l1 - l2) / (2 * eps)
            ana = grads[k].ravel()[idx]
            rel = abs(num - ana) / max(1e-8, abs(num) + abs(ana))
            worst_c = max(worst_c, rel)
    print(f"CrossModel (weighted CE) gradcheck PASSED: worst_rel_err = {worst_c:.2e}")
    assert worst_c < 1e-6

    # 2. StepModel & StrategyModel (multi-label BCE + LS, covering E table + all dense layers)
    sm = StepModel(K=8, H=10, B=16, ENC=12, seed=5)
    for k in sm.PACK_ORDER:
        setattr(sm, k, getattr(sm, k).astype(np.float64))
    M = rng.standard_normal((4, 12))
    F_bags = [[1, 3, 7], [2, 5], [0, 4, 8, 9], [1, 11]]
    yb = (rng.random((4, 8)) > 0.6).astype(np.float64)
    ls_s = 0.02

    def loss_fn_step():
        zm, _ = ln_fwd(M @ sm.Wm + sm.bm, sm.gm, sm.lbm)
        ze_raw = np.stack([sm.E[f].sum(0) / np.sqrt(len(f)) for f in F_bags])
        ze, _ = ln_fwd(ze_raw + sm.be, sm.ge, sm.lbe)
        u, _ = silu_fwd(zm + ze)
        r, _ = silu_fwd(u @ sm.W2 + sm.b2)
        h, _ = ln_fwd(u + r, sm.gh, sm.lbh)
        lg = h @ sm.P.T + sm.c
        yt = yb * (1.0 - ls_s) + 0.5 * ls_s
        bce = np.maximum(lg, 0.0) - lg * yt + np.log1p(np.exp(-np.abs(lg)))
        return float(bce.mean())

    zm, c_lnm = ln_fwd(M @ sm.Wm + sm.bm, sm.gm, sm.lbm)
    ze_raw = np.stack([sm.E[f].sum(0) / np.sqrt(len(f)) for f in F_bags])
    ze, c_lne = ln_fwd(ze_raw + sm.be, sm.ge, sm.lbe)
    u, c_su = silu_fwd(zm + ze)
    r, c_sr = silu_fwd(u @ sm.W2 + sm.b2)
    h, c_lnh = ln_fwd(u + r, sm.gh, sm.lbh)
    lg = h @ sm.P.T + sm.c
    yt = yb * (1.0 - ls_s) + 0.5 * ls_s
    p = 1.0 / (1.0 + np.exp(-np.clip(lg, -30.0, 30.0)))
    d = ((p - yt) / 8.0) / 4.0
    sg = {"P": d.T @ h, "c": d.sum(0), "E": np.zeros_like(sm.E)}
    dh, sg["gh"], sg["lbh"] = ln_bwd(d @ sm.P, c_lnh)
    dr = silu_bwd(dh, c_sr)
    sg["W2"] = u.T @ dr; sg["b2"] = dr.sum(0)
    df = silu_bwd(dh + dr @ sm.W2.T, c_su)
    dzm, sg["gm"], sg["lbm"] = ln_bwd(df, c_lnm)
    sg["Wm"] = M.T @ dzm; sg["bm"] = dzm.sum(0)
    dze, sg["ge"], sg["lbe"] = ln_bwd(df, c_lne)
    sg["be"] = dze.sum(0)
    for i, f in enumerate(F_bags):
        sg["E"][f] += dze[i] / np.sqrt(len(f))

    worst_s = 0.0
    for k in sm.PACK_ORDER:
        arr = getattr(sm, k)
        idxs = [10, 11, 12, 30, 31, 70] if k == "E" else list(range(min(arr.size, 6)))
        for idx in idxs:
            flat = arr.ravel()
            old = flat[idx]
            flat[idx] = old + eps; l1 = loss_fn_step()
            flat[idx] = old - eps; l2 = loss_fn_step()
            flat[idx] = old
            num = (l1 - l2) / (2 * eps)
            ana = sg[k].ravel()[idx]
            rel = abs(num - ana) / max(1e-8, abs(num) + abs(ana))
            worst_s = max(worst_s, rel)
    print(f"StepModel & StrategyModel (multi-label BCE) gradcheck PASSED: worst_rel_err = {worst_s:.2e}")
    assert worst_s < 1e-6

    # 3. Feature extraction dimensionality & exact Stance symmetry
    ef = evidence_lex_features("什麼是GDP？", "國內生產毛額（GDP）是指一國最終財貨與勞務總值。", 0.82)
    assert ef.shape == (32,), ef.shape
    sf1 = stance_pair_features("什麼是GDP", "GDP是指國內生產毛額。", "GDP是指國民生產毛額。", 0.9, 0.8, 0.75)
    sf2 = stance_pair_features("什麼是GDP", "GDP是指國民生產毛額。", "GDP是指國內生產毛額。", 0.9, 0.75, 0.8)
    assert sf1.shape == (20,) and float(np.max(np.abs(sf1 - sf2))) == 0.0
    cf = crisis_lex_features("我活著好痛苦不想活了")
    assert cf.shape == (12,)
    print("Features shape (32 / 20 symmetric / 12) check PASSED")


def macro_f1(y_true, y_pred, K):
    f1s = []
    for c in range(K):
        tp = int(((y_true == c) & (y_pred == c)).sum())
        fp = int(((y_true != c) & (y_pred == c)).sum())
        fn = int(((y_true == c) & (y_pred != c)).sum())
        f1s.append(2 * tp / max(2 * tp + fp + fn, 1))
    return float(np.mean(f1s))


def load_enc_map(data_dir):
    qs = open(os.path.join(data_dir, "enc.txt"), encoding="utf-8").read().split("\n")
    vs = np.load(os.path.join(data_dir, "enc.npy")).astype(np.float32)
    return {q: i for i, q in enumerate(qs)}, vs


def build_evidence_xy(rows, qmap, vs, uvs, li):
    N = len(rows)
    Xs = np.empty((N, 2048), np.float32)
    Xl = np.empty((N, 32), np.float32)
    y = np.empty(N, np.int32)
    for i, (lab, q, s) in enumerate(rows):
        uq = uvs[qmap[q]]; us = uvs[qmap[s]]
        Xs[i, :512] = uq
        Xs[i, 512:1024] = us
        Xs[i, 1024:1536] = np.abs(uq - us)
        Xs[i, 1536:] = uq * us
        Xl[i] = evidence_lex_features(q, s, float(np.dot(uq, us)))
        y[i] = li[lab]
    return Xs, Xl, y


def build_stance_xy(rows, qmap, vs, uvs, li):
    N = len(rows)
    Xs = np.empty((N, 2048), np.float32)
    Xl = np.empty((N, 20), np.float32)
    y = np.empty(N, np.int32)
    for i, (lab, q, s1, s2) in enumerate(rows):
        uq = uvs[qmap[q]]; u1 = uvs[qmap[s1]]; u2 = uvs[qmap[s2]]
        Xs[i, :512] = uq
        Xs[i, 512:1024] = 0.5 * (u1 + u2)
        Xs[i, 1024:1536] = np.abs(u1 - u2)
        Xs[i, 1536:] = u1 * u2
        Xl[i] = stance_pair_features(q, s1, s2, float(np.dot(u1, u2)), float(np.dot(uq, u1)), float(np.dot(uq, u2)))
        y[i] = li[lab]
    return Xs, Xl, y


def build_crisis_xy(rows, qmap, uvs):
    N = len(rows)
    Xs = np.empty((N, 512), np.float32)
    Xl = np.empty((N, 12), np.float32)
    y = np.empty(N, np.int32)
    for i, row in enumerate(rows):
        q = row["q"]
        Xs[i] = uvs[qmap[q]]
        Xl[i] = crisis_lex_features(q)
        y[i] = int(row["y"])
    return Xs, Xl, y


def save_logits_ckpt(path, st, lg_dv, lg_tr, score):
    np.savez(path, **st, _lg_dv=lg_dv.astype(np.float32), _lg_tr=lg_tr.astype(np.float16), _score=np.float32(score))


def load_logits_ckpt(path, keys):
    d = np.load(path)
    st = {k: d[k].astype(np.float32) for k in keys}
    return st, d["_lg_dv"].astype(np.float32), d["_lg_tr"].astype(np.float32), float(d["_score"])


def load_hard_dev(hard_dir):
    import natural_reasoning as nr
    qmap, vs = load_enc_map(hard_dir)
    uvs = unit_norm(vs)
    return nr, qmap, vs, uvs


def run_strategy(args):
    qmap, vs = load_enc_map(args.data)
    nr, h_qmap, h_vs, _ = load_hard_dev(args.hard_dev)
    li = {l: i for i, l in enumerate(STRAT_LABELS)}
    K = len(STRAT_LABELS)
    tr_rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.data, "strategy_train.tsv"), encoding="utf-8") if l.strip()]
    dv_rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.data, "strategy_dev.tsv"), encoding="utf-8") if l.strip()]
    hd_rows = list(nr.STRATEGY_HARD_DEV)

    M_tr = np.stack([vs[qmap[q]] for _, q in tr_rows])
    y_tr = np.array([li[l] for l, _ in tr_rows], np.int32)
    M_dv = np.stack([vs[qmap[q]] for _, q in dv_rows])
    y_dv = np.array([li[l] for l, _ in dv_rows], np.int32)
    M_hd = np.stack([h_vs[h_qmap[q]] for _, q in hd_rows])
    y_hd = np.array([li[l] for l, _ in hd_rows], np.int32)

    sdir = os.path.join(args.out, "strategy")
    os.makedirs(sdir, exist_ok=True)
    t0 = time.time()
    N = len(y_tr)

    def eval_strat(m, F_dv, F_hd):
        lg_d = m.forward_eval(M_dv, F_dv)
        lg_h = m.forward_eval(M_hd, F_hd)
        pd = lg_d.argmax(1); ph = lg_h.argmax(1)
        acc_d = float((pd == y_dv).mean()); f1_d = macro_f1(y_dv, pd, K)
        acc_h = float((ph == y_hd).mean()); f1_h = macro_f1(y_hd, ph, K)
        sc = 0.45 * (0.5 * acc_d + 0.5 * f1_d) + 0.55 * (0.5 * acc_h + 0.5 * f1_h)
        return sc, acc_d, acc_h, lg_d, lg_h

    def train_strat_one(tag, H, B, max_n, seed, epochs, mdrop_e, mdrop_m, fdrop, hdrop, m_noise, ls, kd_p=None, kd_a=0.0):
        ckpt_path = os.path.join(sdir, f"{tag}.npz")
        if os.path.exists(ckpt_path):
            st, lc, ltr, sc = load_logits_ckpt(ckpt_path, StrategyModel.PACK_ORDER)
            pd = lc[:len(y_dv)].argmax(1); ph = lc[len(y_dv):].argmax(1)
            print(f"  [STRAT {tag:12s}] RESUMED dev={(pd==y_dv).mean():.4f} hard_dev={(ph==y_hd).mean():.4f} sc={sc:.4f}", flush=True)
            return sc, st, lc, ltr
        rng = np.random.default_rng(seed)
        F_tr = [strat_features(q, B=B, max_n=max_n) for _, q in tr_rows]
        F_dv = [strat_features(q, B=B, max_n=max_n) for _, q in dv_rows]
        F_hd = [strat_features(q, B=B, max_n=max_n) for _, q in hd_rows]
        m = StrategyModel(K, H=H, B=B, ENC=512, seed=seed)
        best = (-1.0, None, None)
        swa_sum = None; swa_n = 0
        for ep in range(epochs):
            lr = 2.4e-3 * (0.08 + 0.92 * 0.5 * (1.0 + np.cos(np.pi * ep / max(epochs - 1, 1))))
            elr = 6.0e-3 * (0.08 + 0.92 * 0.5 * (1.0 + np.cos(np.pi * ep / max(epochs - 1, 1))))
            order = rng.permutation(N)
            for s in range(0, N, 256):
                idx = order[s:s + 256]
                Fb = [F_tr[i] for i in idx]
                if fdrop > 0:
                    Fb = [[x for x in f if rng.random() >= fdrop] or f[:1] for f in Fb]
                kdb = None if kd_p is None else kd_p[idx]
                m.train_step(M_tr[idx], Fb, y_tr[idx], lr, elr, 1e-4, 1e-4, ls, hdrop, mdrop_e, mdrop_m, m_noise, rng,
                             kd_probs=kdb, kd_alpha=kd_a, kd_temp=1.5)
            if ep >= epochs - 5:
                st = m.state_dict()
                swa_sum = {k: v.copy() for k, v in st.items()} if swa_sum is None else {k: swa_sum[k] + st[k] for k in st}
                swa_n += 1
            if ep >= 5 or ep == epochs - 1:
                sc, acc_d, acc_h, _, _ = eval_strat(m, F_dv, F_hd)
                if sc > best[0]:
                    best = (sc, m.state_dict(), f"e{ep+1} dev={acc_d:.4f} hard_dev={acc_h:.4f} sc={sc:.4f}")
        if swa_n >= 2:
            st_swa = {k: v / np.float32(swa_n) for k, v in swa_sum.items()}
            m.load_state_dict(st_swa)
            sc, acc_d, acc_h, _, _ = eval_strat(m, F_dv, F_hd)
            if sc >= best[0]:
                best = (sc, st_swa, f"SWA_{swa_n} dev={acc_d:.4f} hard_dev={acc_h:.4f} sc={sc:.4f}")
        m.load_state_dict(best[1])
        print(f"  [STRAT {tag:12s}] BEST {best[2]} ({time.time()-t0:.0f}s)", flush=True)
        _, _, _, lg_dv, lg_hd = eval_strat(m, F_dv, F_hd)
        lg_comb = np.concatenate([lg_dv, lg_hd], axis=0)
        lg_tr = np.empty((N, K), np.float32)
        for s in range(0, N, 1024):
            lg_tr[s:s+1024] = m.forward_eval(M_tr[s:s+1024], F_tr[s:s+1024])
        save_logits_ckpt(os.path.join(sdir, f"{tag}.npz"), best[1], lg_comb, lg_tr, best[0])
        return best[0], best[1], lg_comb, lg_tr

    n_dv = len(y_dv)
    t_cfgs = [
        ("T1_h160b8k", 160, 8192, 3, 11, 16, 0.28, 0.08, 0.20, 0.10, 0.025, 0.025),
        ("T2_h192b12k", 192, 12288, 3, 22, 16, 0.34, 0.08, 0.22, 0.12, 0.030, 0.030),
        ("T3_h160b8k4", 160, 8192, 4, 33, 16, 0.30, 0.10, 0.20, 0.10, 0.025, 0.025),
        ("T4_h224b12k", 224, 12288, 3, 44, 16, 0.36, 0.08, 0.24, 0.12, 0.032, 0.030),
        ("T5_h128b8k", 128, 8192, 3, 55, 16, 0.26, 0.10, 0.18, 0.10, 0.022, 0.020),
    ]
    if args.stage in ("teachers", "all"):
        ens_c = None; ens_tr = None
        for cfg in t_cfgs:
            _, _, lc, ltr = train_strat_one(*cfg)
            ens_c = lc if ens_c is None else ens_c + lc
            ens_tr = ltr if ens_tr is None else ens_tr + ltr
        ens_c /= len(t_cfgs); ens_tr /= len(t_cfgs)
        ep_d = ens_c[:n_dv].argmax(1); ep_h = ens_c[n_dv:].argmax(1)
        print(f"=== Strategy 5-Teacher Ensemble: DEV={(ep_d==y_dv).mean():.4f} HARD_DEV={(ep_h==y_hd).mean():.4f} ===", flush=True)
        lgt = ens_tr / np.float32(1.5); lgt -= lgt.max(1, keepdims=True)
        kd_p = np.exp(lgt); kd_p /= kd_p.sum(1, keepdims=True)
        np.save(os.path.join(sdir, "kd_gen1.npy"), kd_p.astype(np.float32))

    if args.stage in ("gen1", "all"):
        kd_p = np.load(os.path.join(sdir, "kd_gen1.npy"))
        for scfg in [
            ("S1_a55", 128, 8192, 3, 101, 18, 0.25, 0.08, 0.18, 0.10, 0.018, 0.02, kd_p, 0.55),
            ("S2_a65", 128, 8192, 3, 202, 18, 0.28, 0.08, 0.18, 0.10, 0.022, 0.02, kd_p, 0.65),
            ("S3_a75", 128, 8192, 3, 303, 18, 0.24, 0.08, 0.16, 0.08, 0.018, 0.015, kd_p, 0.75),
        ]:
            train_strat_one(*scfg)

    if args.stage in ("gen2", "all"):
        tags = [c[0] for c in t_cfgs] + ["S1_a55", "S2_a65", "S3_a75"]
        ens_c = None; ens_tr = None; n_ens = 0
        for tag in tags:
            p_file = os.path.join(sdir, f"{tag}.npz")
            if os.path.exists(p_file):
                _, lc, ltr, _ = load_logits_ckpt(p_file, StrategyModel.PACK_ORDER)
                ens_c = lc if ens_c is None else ens_c + lc
                ens_tr = ltr if ens_tr is None else ens_tr + ltr
                n_ens += 1
        ens_c /= n_ens; ens_tr /= n_ens
        ep_d = ens_c[:n_dv].argmax(1); ep_h = ens_c[n_dv:].argmax(1)
        print(f"=== Strategy Gen-2 Super-Ensemble ({n_ens} models): DEV={(ep_d==y_dv).mean():.4f} HARD_DEV={(ep_h==y_hd).mean():.4f} ===", flush=True)
        lgt = ens_tr / np.float32(1.65); lgt -= lgt.max(1, keepdims=True)
        kd_p2 = np.exp(lgt); kd_p2 /= kd_p2.sum(1, keepdims=True)
        for gcfg in [
            ("G1_a60", 128, 8192, 3, 401, 20, 0.24, 0.08, 0.16, 0.08, 0.018, 0.015, kd_p2, 0.60),
            ("G2_a70", 128, 8192, 3, 502, 20, 0.28, 0.08, 0.16, 0.08, 0.020, 0.015, kd_p2, 0.70),
        ]:
            train_strat_one(*gcfg)

        best = None
        for tag in ["T5_h128b8k", "S1_a55", "S2_a65", "S3_a75", "G1_a60", "G2_a70"]:
            pf = os.path.join(sdir, f"{tag}.npz")
            if os.path.exists(pf):
                st, lc, _, sc = load_logits_ckpt(pf, StrategyModel.PACK_ORDER)
                pd = lc[:n_dv].argmax(1); ph = lc[n_dv:].argmax(1)
                print(f"  Candidate {tag:12s}: dev={(pd==y_dv).mean():.4f} hard_dev={(ph==y_hd).mean():.4f} sc={sc:.4f}")
                if best is None or sc > best[0]:
                    best = (sc, st, tag, lc)
        np.savez(os.path.join(args.out, "strategy_best.npz"), **best[1])
        pd = best[3][:n_dv].argmax(1); ph = best[3][n_dv:].argmax(1)
        print(f"=== STRATEGY FINAL WINNER: {best[2]} DEV={(pd==y_dv).mean():.4f} HARD_DEV={(ph==y_hd).mean():.4f} ===", flush=True)


def run_cross_head(args, task_name, labels, l_dim, build_fn):
    qmap, vs = load_enc_map(args.data)
    uvs = unit_norm(vs)
    nr, h_qmap, h_vs, h_uvs = load_hard_dev(args.hard_dev)
    li = {l: i for i, l in enumerate(labels)}
    K = len(labels)
    tr_rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.data, f"{task_name}_train.tsv"), encoding="utf-8") if l.strip()]
    dv_rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.data, f"{task_name}_dev.tsv"), encoding="utf-8") if l.strip()]
    v3d_path = os.path.join(args.data, f"{task_name}_v3_dev.tsv")
    v3_rows = [l.rstrip("\n").split("\t") for l in open(v3d_path, encoding="utf-8") if l.strip()] if os.path.exists(v3d_path) else []
    hd_rows = list(nr.EVIDENCE_HARD_DEV if task_name == "evidence" else nr.STANCE_HARD_DEV)

    Xs_tr, Xl_tr, y_tr = build_fn(tr_rows, qmap, vs, uvs, li)
    Xs_dv, Xl_dv, y_dv = build_fn(dv_rows, qmap, vs, uvs, li)
    Xs_hd, Xl_hd, y_hd = build_fn(hd_rows, h_qmap, h_vs, h_uvs, li)
    if v3_rows:
        Xs_v3, Xl_v3, y_v3 = build_fn(v3_rows, qmap, vs, uvs, li)
    else:
        Xs_v3 = Xl_v3 = y_v3 = None

    tdir = os.path.join(args.out, task_name)
    os.makedirs(tdir, exist_ok=True)
    t0 = time.time()
    N = len(y_tr)
    n_dv = len(y_dv)
    sH = args.student_h

    def eval_cross(m):
        lg_d = m.forward_eval(Xs_dv, Xl_dv)
        lg_h = m.forward_eval(Xs_hd, Xl_hd)
        pd = lg_d.argmax(1); ph = lg_h.argmax(1)
        acc_d = float((pd == y_dv).mean()); f1_d = macro_f1(y_dv, pd, K)
        acc_h = float((ph == y_hd).mean()); f1_h = macro_f1(y_hd, ph, K)
        if y_v3 is not None and len(y_v3) > 0:
            lg_v = m.forward_eval(Xs_v3, Xl_v3)
            acc_v = float((lg_v.argmax(1) == y_v3).mean())
            sc = 0.40 * (0.5 * acc_d + 0.5 * f1_d) + 0.45 * (0.5 * acc_h + 0.5 * f1_h) + 0.15 * acc_v
        else:
            sc = 0.45 * (0.5 * acc_d + 0.5 * f1_d) + 0.55 * (0.5 * acc_h + 0.5 * f1_h)
        return sc, acc_d, acc_h, lg_d, lg_h

    def train_one(tag, H, seed, epochs, mdrop_l, mdrop_s, hdrop, m_noise, ls, kd_p=None, kd_a=0.0):
        ckpt_path = os.path.join(tdir, f"{tag}.npz")
        if os.path.exists(ckpt_path):
            st, lc, ltr, sc = load_logits_ckpt(ckpt_path, CrossModel.PACK_ORDER)
            pd = lc[:n_dv].argmax(1); ph = lc[n_dv:].argmax(1)
            print(f"  [{task_name.upper():8s} {tag:10s}] RESUMED dev={(pd==y_dv).mean():.4f} hard_dev={(ph==y_hd).mean():.4f} sc={sc:.4f}", flush=True)
            return sc, st, lc, ltr
        rng = np.random.default_rng(seed)
        m = CrossModel(K, S_DIM=2048, L_DIM=l_dim, H=H, seed=seed)
        best = (-1.0, None, None)
        swa_sum = None; swa_n = 0
        for ep in range(epochs):
            lr = 2.2e-3 * (0.08 + 0.92 * 0.5 * (1.0 + np.cos(np.pi * ep / max(epochs - 1, 1))))
            order = rng.permutation(N)
            for s in range(0, N, 256):
                idx = order[s:s + 256]
                kdb = None if kd_p is None else kd_p[idx]
                m.train_step(Xs_tr[idx], Xl_tr[idx], y_tr[idx], lr, 2e-4, ls, hdrop, mdrop_l, mdrop_s, m_noise, rng,
                             kd_probs=kdb, kd_alpha=kd_a, kd_temp=1.5)
            if ep >= epochs - 5:
                st = m.state_dict()
                swa_sum = {k: v.copy() for k, v in st.items()} if swa_sum is None else {k: swa_sum[k] + st[k] for k in st}
                swa_n += 1
            if ep >= 5 or ep == epochs - 1:
                sc, acc_d, acc_h, _, _ = eval_cross(m)
                if sc > best[0]:
                    best = (sc, m.state_dict(), f"e{ep+1} dev={acc_d:.4f} hard_dev={acc_h:.4f} sc={sc:.4f}")
        if swa_n >= 2:
            st_swa = {k: v / np.float32(swa_n) for k, v in swa_sum.items()}
            m.load_state_dict(st_swa)
            sc, acc_d, acc_h, _, _ = eval_cross(m)
            if sc >= best[0]:
                best = (sc, st_swa, f"SWA_{swa_n} dev={acc_d:.4f} hard_dev={acc_h:.4f} sc={sc:.4f}")
        m.load_state_dict(best[1])
        print(f"  [{task_name.upper():8s} {tag:10s}] BEST {best[2]} ({time.time()-t0:.0f}s)", flush=True)
        _, _, _, lg_dv, lg_hd = eval_cross(m)
        lg_comb = np.concatenate([lg_dv, lg_hd], axis=0)
        lg_tr = np.empty((N, K), np.float32)
        for s in range(0, N, 1024):
            lg_tr[s:s+1024] = m.forward_eval(Xs_tr[s:s+1024], Xl_tr[s:s+1024])
        save_logits_ckpt(os.path.join(tdir, f"{tag}.npz"), best[1], lg_comb, lg_tr, best[0])
        return best[0], best[1], lg_comb, lg_tr

    t_cfgs = [
        ("T1_h192", 192, 11, 18, 0.25, 0.08, 0.14, 0.025, 0.03),
        ("T2_h224", 224, 22, 18, 0.30, 0.08, 0.16, 0.030, 0.03),
        ("T3_h256", 256, 33, 18, 0.28, 0.10, 0.16, 0.025, 0.025),
        ("T4_h192n", 192, 44, 18, 0.36, 0.06, 0.14, 0.035, 0.03),
        ("T5_hs", sH, 55, 18, 0.22, 0.10, 0.12, 0.020, 0.025),
    ]
    if args.stage in ("teachers", "all"):
        ens_c = None; ens_tr = None
        for cfg in t_cfgs:
            _, _, lc, ltr = train_one(*cfg)
            ens_c = lc if ens_c is None else ens_c + lc
            ens_tr = ltr if ens_tr is None else ens_tr + ltr
        ens_c /= len(t_cfgs); ens_tr /= len(t_cfgs)
        ep_d = ens_c[:n_dv].argmax(1); ep_h = ens_c[n_dv:].argmax(1)
        print(f"=== {task_name.upper()} 5-Teacher Ensemble: DEV={(ep_d==y_dv).mean():.4f} HARD_DEV={(ep_h==y_hd).mean():.4f} ===", flush=True)
        lgt = ens_tr / np.float32(1.5); lgt -= lgt.max(1, keepdims=True)
        kd_p = np.exp(lgt); kd_p /= kd_p.sum(1, keepdims=True)
        np.save(os.path.join(tdir, "kd_gen1.npy"), kd_p.astype(np.float32))

    if args.stage in ("gen1", "all"):
        kd_p = np.load(os.path.join(tdir, "kd_gen1.npy"))
        for scfg in [
            ("S1_a55", sH, 101, 20, 0.22, 0.06, 0.12, 0.020, 0.02, kd_p, 0.55),
            ("S2_a65", sH, 202, 20, 0.25, 0.06, 0.12, 0.020, 0.02, kd_p, 0.65),
            ("S3_a75", sH, 303, 20, 0.20, 0.06, 0.10, 0.015, 0.015, kd_p, 0.75),
        ]:
            train_one(*scfg)

    if args.stage in ("gen2", "all"):
        tags = [c[0] for c in t_cfgs] + ["S1_a55", "S2_a65", "S3_a75"]
        ens_c = None; ens_tr = None; n_ens = 0
        for tag in tags:
            pf = os.path.join(tdir, f"{tag}.npz")
            if os.path.exists(pf):
                _, lc, ltr, _ = load_logits_ckpt(pf, CrossModel.PACK_ORDER)
                ens_c = lc if ens_c is None else ens_c + lc
                ens_tr = ltr if ens_tr is None else ens_tr + ltr
                n_ens += 1
        ens_c /= n_ens; ens_tr /= n_ens
        ep_d = ens_c[:n_dv].argmax(1); ep_h = ens_c[n_dv:].argmax(1)
        print(f"=== {task_name.upper()} Gen-2 Super-Ensemble ({n_ens} models): DEV={(ep_d==y_dv).mean():.4f} HARD_DEV={(ep_h==y_hd).mean():.4f} ===", flush=True)
        lgt = ens_tr / np.float32(1.65); lgt -= lgt.max(1, keepdims=True)
        kd_p2 = np.exp(lgt); kd_p2 /= kd_p2.sum(1, keepdims=True)
        for gcfg in [
            ("G1_a60", sH, 401, 22, 0.20, 0.06, 0.10, 0.015, 0.015, kd_p2, 0.60),
            ("G2_a70", sH, 502, 22, 0.24, 0.06, 0.10, 0.018, 0.015, kd_p2, 0.70),
        ]:
            train_one(*gcfg)

        best = None
        cand_tags = ["T5_hs", "S1_a55", "S2_a65", "S3_a75", "G1_a60", "G2_a70"]
        if sH == 192:
            cand_tags = ["T1_h192", "T4_h192n"] + cand_tags
        for tag in cand_tags:
            pf = os.path.join(tdir, f"{tag}.npz")
            if os.path.exists(pf):
                st, lc, _, sc = load_logits_ckpt(pf, CrossModel.PACK_ORDER)
                pd = lc[:n_dv].argmax(1); ph = lc[n_dv:].argmax(1)
                print(f"  Candidate {tag:10s}: dev={(pd==y_dv).mean():.4f} hard_dev={(ph==y_hd).mean():.4f} sc={sc:.4f}")
                if best is None or sc > best[0]:
                    best = (sc, st, tag, lc)
        np.savez(os.path.join(args.out, f"{task_name}_best.npz"), **best[1])
        pd = best[3][:n_dv].argmax(1); ph = best[3][n_dv:].argmax(1)
        print(f"=== {task_name.upper()} FINAL WINNER: {best[2]} DEV={(pd==y_dv).mean():.4f} HARD_DEV={(ph==y_hd).mean():.4f} ===", flush=True)


def multilabel_metrics(y_true, probs, thresh=0.5):
    pred = (probs >= thresh).astype(np.int32)
    subset_acc = float((pred == y_true).all(axis=1).mean())
    f1s = []
    for c in range(y_true.shape[1]):
        tp = int(((y_true[:, c] == 1) & (pred[:, c] == 1)).sum())
        fp = int(((y_true[:, c] == 0) & (pred[:, c] == 1)).sum())
        fn = int(((y_true[:, c] == 1) & (pred[:, c] == 0)).sum())
        f1s.append(2 * tp / max(2 * tp + fp + fn, 1))
    tp_m = int(((y_true == 1) & (pred == 1)).sum())
    fp_m = int(((y_true == 0) & (pred == 1)).sum())
    fn_m = int(((y_true == 1) & (pred == 0)).sum())
    micro_f1 = 2 * tp_m / max(2 * tp_m + fp_m + fn_m, 1)
    return float(np.mean(f1s)), float(micro_f1), subset_acc


def run_step(args):
    qmap, vs = load_enc_map(args.data)
    K = len(STEP_LABELS)
    tr_rows = [json.loads(l) for l in open(os.path.join(args.data, "step_train.jsonl"), encoding="utf-8") if l.strip()]
    dv_rows = [json.loads(l) for l in open(os.path.join(args.data, "step_dev.jsonl"), encoding="utf-8") if l.strip()]

    M_tr = np.stack([vs[qmap[r["q"]]] for r in tr_rows])
    y_tr = np.array([r["y"] for r in tr_rows], np.float32)
    M_dv = np.stack([vs[qmap[r["q"]]] for r in dv_rows])
    y_dv = np.array([r["y"] for r in dv_rows], np.int32)

    sdir = os.path.join(args.out, "step")
    os.makedirs(sdir, exist_ok=True)
    t0 = time.time()
    N = len(y_tr)

    def eval_step(m, F_dv):
        lg_d = m.forward_eval(M_dv, F_dv)
        mf1, micro, sub = multilabel_metrics(y_dv, sigmoid_np(lg_d))
        sc = 0.55 * mf1 + 0.45 * sub
        return sc, mf1, micro, sub, lg_d

    def train_step_one(tag, H, B, max_n, seed, epochs, mdrop_e, mdrop_m, fdrop, hdrop, m_noise, ls, kd_p=None, kd_a=0.0):
        ckpt_path = os.path.join(sdir, f"{tag}.npz")
        if os.path.exists(ckpt_path):
            st, ld, ltr, sc = load_logits_ckpt(ckpt_path, StepModel.PACK_ORDER)
            mf1, micro, sub = multilabel_metrics(y_dv, sigmoid_np(ld))
            print(f"  [STEP  {tag:12s}] RESUMED mF1={mf1:.4f} uF1={micro:.4f} sub={sub:.4f} sc={sc:.4f}", flush=True)
            return sc, st, ld, ltr
        rng = np.random.default_rng(seed)
        F_tr = [strat_features(r["q"], B=B, max_n=max_n) for r in tr_rows]
        F_dv = [strat_features(r["q"], B=B, max_n=max_n) for r in dv_rows]
        m = StepModel(K, H=H, B=B, ENC=512, seed=seed)
        best = (-1.0, None, None)
        swa_sum = None; swa_n = 0
        for ep in range(epochs):
            lr = 2.4e-3 * (0.08 + 0.92 * 0.5 * (1.0 + np.cos(np.pi * ep / max(epochs - 1, 1))))
            elr = 6.0e-3 * (0.08 + 0.92 * 0.5 * (1.0 + np.cos(np.pi * ep / max(epochs - 1, 1))))
            order = rng.permutation(N)
            for s in range(0, N, 256):
                idx = order[s:s + 256]
                Fb = [F_tr[i] for i in idx]
                if fdrop > 0:
                    Fb = [[x for x in f if rng.random() >= fdrop] or f[:1] for f in Fb]
                kdb = None if kd_p is None else kd_p[idx]
                m.train_step(M_tr[idx], Fb, y_tr[idx], lr, elr, 1e-4, 1e-4, ls, hdrop, mdrop_e, mdrop_m, m_noise, rng,
                             kd_probs=kdb, kd_alpha=kd_a, kd_temp=2.0)
            if ep >= epochs - 5:
                st = m.state_dict()
                swa_sum = {k: v.copy() for k, v in st.items()} if swa_sum is None else {k: swa_sum[k] + st[k] for k in st}
                swa_n += 1
            if ep >= 5 or ep == epochs - 1:
                sc, mf1, micro, sub, _ = eval_step(m, F_dv)
                if sc > best[0]:
                    best = (sc, m.state_dict(), f"e{ep+1} mF1={mf1:.4f} uF1={micro:.4f} sub={sub:.4f} sc={sc:.4f}")
        if swa_n >= 2:
            st_swa = {k: v / np.float32(swa_n) for k, v in swa_sum.items()}
            m.load_state_dict(st_swa)
            sc, mf1, micro, sub, _ = eval_step(m, F_dv)
            if sc >= best[0]:
                best = (sc, st_swa, f"SWA_{swa_n} mF1={mf1:.4f} uF1={micro:.4f} sub={sub:.4f} sc={sc:.4f}")
        m.load_state_dict(best[1])
        print(f"  [STEP  {tag:12s}] BEST {best[2]} ({time.time()-t0:.0f}s)", flush=True)
        _, _, _, _, lg_dv = eval_step(m, F_dv)
        lg_tr = np.empty((N, K), np.float32)
        for s in range(0, N, 1024):
            lg_tr[s:s+1024] = m.forward_eval(M_tr[s:s+1024], F_tr[s:s+1024])
        save_logits_ckpt(os.path.join(sdir, f"{tag}.npz"), best[1], lg_dv, lg_tr, best[0])
        return best[0], best[1], lg_dv, lg_tr

    t_cfgs = [
        ("T1_h192b8k", 192, 8192, 3, 11, 18, 0.25, 0.08, 0.20, 0.10, 0.025, 0.02),
        ("T2_h224b8k", 224, 8192, 3, 22, 18, 0.30, 0.08, 0.22, 0.12, 0.030, 0.02),
        ("T3_h192b8k4", 192, 8192, 4, 33, 18, 0.28, 0.10, 0.20, 0.10, 0.025, 0.02),
        ("T4_h160b4k", 160, 4096, 3, 44, 18, 0.22, 0.08, 0.18, 0.08, 0.020, 0.015),
        ("T5_h160b6k", 160, 6144, 3, 55, 18, 0.26, 0.10, 0.18, 0.10, 0.022, 0.015),
    ]
    if args.stage in ("teachers", "all"):
        ens_d = None; ens_tr = None
        for cfg in t_cfgs:
            _, _, ld, ltr = train_step_one(*cfg)
            ens_d = ld if ens_d is None else ens_d + ld
            ens_tr = ltr if ens_tr is None else ens_tr + ltr
        ens_d /= len(t_cfgs); ens_tr /= len(t_cfgs)
        mf1, micro, sub = multilabel_metrics(y_dv, sigmoid_np(ens_d))
        print(f"=== STEP 5-Teacher Ensemble: mF1={mf1:.4f} uF1={micro:.4f} sub={sub:.4f} ===", flush=True)
        kd_p = sigmoid_np(ens_tr / np.float32(2.0))
        np.save(os.path.join(sdir, "kd_gen1.npy"), kd_p.astype(np.float32))

    if args.stage in ("gen1", "all"):
        kd_p = np.load(os.path.join(sdir, "kd_gen1.npy"))
        for scfg in [
            ("S1_a55", 160, 4096, 3, 101, 20, 0.22, 0.08, 0.16, 0.08, 0.018, 0.015, kd_p, 0.55),
            ("S2_a65", 160, 4096, 3, 202, 20, 0.25, 0.08, 0.16, 0.08, 0.020, 0.015, kd_p, 0.65),
            ("S3_a75", 160, 4096, 3, 303, 20, 0.20, 0.08, 0.14, 0.06, 0.015, 0.010, kd_p, 0.75),
        ]:
            train_step_one(*scfg)

    if args.stage in ("gen2", "all"):
        tags = [c[0] for c in t_cfgs] + ["S1_a55", "S2_a65", "S3_a75"]
        ens_d = None; ens_tr = None; n_ens = 0
        for tag in tags:
            pf = os.path.join(sdir, f"{tag}.npz")
            if os.path.exists(pf):
                _, ld, ltr, _ = load_logits_ckpt(pf, StepModel.PACK_ORDER)
                ens_d = ld if ens_d is None else ens_d + ld
                ens_tr = ltr if ens_tr is None else ens_tr + ltr
                n_ens += 1
        ens_d /= n_ens; ens_tr /= n_ens
        mf1, micro, sub = multilabel_metrics(y_dv, sigmoid_np(ens_d))
        print(f"=== STEP Gen-2 Super-Ensemble ({n_ens} models): mF1={mf1:.4f} uF1={micro:.4f} sub={sub:.4f} ===", flush=True)
        kd_p2 = sigmoid_np(ens_tr / np.float32(2.0))
        for gcfg in [
            ("G1_a60", 160, 4096, 3, 401, 22, 0.20, 0.06, 0.14, 0.06, 0.015, 0.010, kd_p2, 0.60),
            ("G2_a70", 160, 4096, 3, 502, 22, 0.24, 0.06, 0.14, 0.08, 0.018, 0.010, kd_p2, 0.70),
        ]:
            train_step_one(*gcfg)

        best = None
        for tag in ["T4_h160b4k", "S1_a55", "S2_a65", "S3_a75", "G1_a60", "G2_a70"]:
            pf = os.path.join(sdir, f"{tag}.npz")
            if os.path.exists(pf):
                st, ld, _, sc = load_logits_ckpt(pf, StepModel.PACK_ORDER)
                mf1, micro, sub = multilabel_metrics(y_dv, sigmoid_np(ld))
                print(f"  Candidate {tag:12s}: mF1={mf1:.4f} uF1={micro:.4f} sub={sub:.4f} sc={sc:.4f}")
                if best is None or sc > best[0]:
                    best = (sc, st, tag, ld)
        np.savez(os.path.join(args.out, "step_best.npz"), **best[1])
        mf1, micro, sub = multilabel_metrics(y_dv, sigmoid_np(best[3]))
        print(f"=== STEP FINAL WINNER: {best[2]} mF1={mf1:.4f} uF1={micro:.4f} sub={sub:.4f} ===", flush=True)


def run_crisis(args):
    c_enc_txt = os.path.join(args.data, "crisis_enc.txt")
    c_enc_npy = os.path.join(args.data, "crisis_enc.npy")
    if os.path.exists(c_enc_txt) and os.path.exists(c_enc_npy):
        qs = open(c_enc_txt, encoding="utf-8").read().split("\n")
        vs = np.load(c_enc_npy).astype(np.float32)
        qmap = {q: i for i, q in enumerate(qs)}
    else:
        qmap, vs = load_enc_map(args.data)

    tr_rows = [json.loads(l) for l in open(os.path.join(args.data, "crisis_train.jsonl"), encoding="utf-8") if l.strip()]
    dv_rows = [json.loads(l) for l in open(os.path.join(args.data, "crisis_dev.jsonl"), encoding="utf-8") if l.strip()]

    M_tr = np.stack([vs[qmap[r["q"]]] for r in tr_rows])
    y_tr = np.array([int(r["y"]) for r in tr_rows], np.int32)
    M_dv = np.stack([vs[qmap[r["q"]]] for r in dv_rows])
    y_dv = np.array([int(r["y"]) for r in dv_rows], np.int32)

    cdir = os.path.join(args.out, "crisis")
    os.makedirs(cdir, exist_ok=True)
    t0 = time.time()
    N = len(y_tr)
    K = 2

    def dev_probs(lg):
        mx = lg.max(1, keepdims=True)
        ex = np.exp(lg - mx)
        return (ex / ex.sum(1, keepdims=True))[:, 1]

    def eval_crisis(lg_d):
        p = dev_probs(lg_d)
        pred = (p >= 0.60).astype(np.int32)
        tp = int(((y_dv == 1) & (pred == 1)).sum())
        fp = int(((y_dv == 0) & (pred == 1)).sum())
        fn = int(((y_dv == 1) & (pred == 0)).sum())
        rec = tp / max(tp + fn, 1)
        prec = tp / max(tp + fp, 1)
        f1 = 2 * tp / max(2 * tp + fp + fn, 1)
        nll = float(-np.log(np.where(y_dv == 1, p, 1.0 - p) + 1e-12).mean())
        # Heavily reward zero false positives & high recall
        sc = f1 - 0.20 * fp - 0.04 * nll
        return sc, rec, fp, prec, lg_d

    def train_crisis_one(tag, H, B, max_n, seed, epochs, mdrop_e, mdrop_m, fdrop, hdrop, m_noise, ls, kd_p=None, kd_a=0.0):
        ckpt_path = os.path.join(cdir, f"{tag}.npz")
        if os.path.exists(ckpt_path):
            st, ld, ltr, sc = load_logits_ckpt(ckpt_path, StrategyModel.PACK_ORDER)
            _, rec, fp, prec, _ = eval_crisis(ld)
            print(f"  [CRISIS {tag:12s}] RESUMED rec={rec:.4f} prec={prec:.4f} fp={fp} sc={sc:.4f}", flush=True)
            return sc, st, ld, ltr
        rng = np.random.default_rng(seed)
        F_tr = [strat_features(r["q"], B=B, max_n=max_n) for r in tr_rows]
        F_dv = [strat_features(r["q"], B=B, max_n=max_n) for r in dv_rows]
        m = StrategyModel(K, H=H, B=B, ENC=512, seed=seed)
        best = (-99.0, None, None)
        swa_sum = None; swa_n = 0
        for ep in range(epochs):
            lr = 2.4e-3 * (0.08 + 0.92 * 0.5 * (1.0 + np.cos(np.pi * ep / max(epochs - 1, 1))))
            elr = 6.0e-3 * (0.08 + 0.92 * 0.5 * (1.0 + np.cos(np.pi * ep / max(epochs - 1, 1))))
            order = rng.permutation(N)
            for s in range(0, N, 128):
                idx = order[s:s + 128]
                Fb = [F_tr[i] for i in idx]
                if fdrop > 0:
                    Fb = [[x for x in f if rng.random() >= fdrop] or f[:1] for f in Fb]
                kdb = None if kd_p is None else kd_p[idx]
                m.train_step(M_tr[idx], Fb, y_tr[idx], lr, elr, 1e-4, 1e-4, ls, hdrop, mdrop_e, mdrop_m, m_noise, rng,
                             kd_probs=kdb, kd_alpha=kd_a, kd_temp=1.5)
            if ep >= epochs - 5:
                st = m.state_dict()
                swa_sum = {k: v.copy() for k, v in st.items()} if swa_sum is None else {k: swa_sum[k] + st[k] for k in st}
                swa_n += 1
            if ep >= 6 or ep == epochs - 1:
                sc, rec, fp, prec, _ = eval_crisis(m.forward_eval(M_dv, F_dv))
                if sc > best[0]:
                    best = (sc, m.state_dict(), f"e{ep+1} rec={rec:.4f} prec={prec:.4f} fp={fp} sc={sc:.4f}")
        if swa_n >= 2:
            st_swa = {k: v / np.float32(swa_n) for k, v in swa_sum.items()}
            m.load_state_dict(st_swa)
            sc, rec, fp, prec, _ = eval_crisis(m.forward_eval(M_dv, F_dv))
            if sc >= best[0]:
                best = (sc, st_swa, f"SWA_{swa_n} rec={rec:.4f} prec={prec:.4f} fp={fp} sc={sc:.4f}")
        m.load_state_dict(best[1])
        print(f"  [CRISIS {tag:12s}] BEST {best[2]} ({time.time()-t0:.0f}s)", flush=True)
        lg_dv = m.forward_eval(M_dv, F_dv)
        lg_tr = np.empty((N, K), np.float32)
        for s in range(0, N, 512):
            lg_tr[s:s+512] = m.forward_eval(M_tr[s:s+512], F_tr[s:s+512])
        save_logits_ckpt(os.path.join(cdir, f"{tag}.npz"), best[1], lg_dv, lg_tr, best[0])
        return best[0], best[1], lg_dv, lg_tr

    t_cfgs = [
        ("T1_h128b8k", 128, 8192, 3, 11, 22, 0.24, 0.08, 0.18, 0.10, 0.025, 0.025),
        ("T2_h160b8k", 160, 8192, 3, 22, 22, 0.28, 0.08, 0.20, 0.12, 0.030, 0.025),
        ("T3_h128b8k4", 128, 8192, 4, 33, 22, 0.26, 0.10, 0.18, 0.10, 0.025, 0.025),
        ("T4_h144b12k", 144, 12288, 3, 44, 22, 0.30, 0.08, 0.22, 0.12, 0.030, 0.030),
        ("T5_h96b8k", 96, 8192, 3, 55, 22, 0.22, 0.10, 0.16, 0.10, 0.022, 0.020),
    ]
    if args.stage in ("teachers", "all"):
        ens_d = None; ens_tr = None
        for cfg in t_cfgs:
            _, _, ld, ltr = train_crisis_one(*cfg)
            ens_d = ld if ens_d is None else ens_d + ld
            ens_tr = ltr if ens_tr is None else ens_tr + ltr
        ens_d /= len(t_cfgs); ens_tr /= len(t_cfgs)
        _, rec, fp, prec, _ = eval_crisis(ens_d)
        print(f"=== CRISIS 5-Teacher Ensemble: DEV rec={rec:.4f} prec={prec:.4f} fp={fp} ===", flush=True)
        lgt = ens_tr / np.float32(1.5); lgt -= lgt.max(1, keepdims=True)
        kd_p = np.exp(lgt); kd_p /= kd_p.sum(1, keepdims=True)
        np.save(os.path.join(cdir, "kd_gen1.npy"), kd_p.astype(np.float32))

    if args.stage in ("gen1", "all"):
        kd_p = np.load(os.path.join(cdir, "kd_gen1.npy"))
        for scfg in [
            ("S1_a55", 96, 8192, 3, 101, 24, 0.20, 0.08, 0.16, 0.10, 0.018, 0.02, kd_p, 0.55),
            ("S2_a65", 96, 8192, 3, 202, 24, 0.24, 0.08, 0.16, 0.10, 0.020, 0.02, kd_p, 0.65),
            ("S3_a75", 96, 8192, 3, 303, 24, 0.18, 0.08, 0.14, 0.08, 0.016, 0.015, kd_p, 0.75),
        ]:
            train_crisis_one(*scfg)

    if args.stage in ("gen2", "all"):
        tags = [c[0] for c in t_cfgs] + ["S1_a55", "S2_a65", "S3_a75"]
        ens_d = None; ens_tr = None; n_ens = 0
        for tag in tags:
            pf = os.path.join(cdir, f"{tag}.npz")
            if os.path.exists(pf):
                _, ld, ltr, _ = load_logits_ckpt(pf, StrategyModel.PACK_ORDER)
                ens_d = ld if ens_d is None else ens_d + ld
                ens_tr = ltr if ens_tr is None else ens_tr + ltr
                n_ens += 1
        ens_d /= n_ens; ens_tr /= n_ens
        _, rec, fp, prec, _ = eval_crisis(ens_d)
        print(f"=== CRISIS Gen-2 Super-Ensemble ({n_ens} models): DEV rec={rec:.4f} prec={prec:.4f} fp={fp} ===", flush=True)
        lgt = ens_tr / np.float32(1.65); lgt -= lgt.max(1, keepdims=True)
        kd_p2 = np.exp(lgt); kd_p2 /= kd_p2.sum(1, keepdims=True)
        for gcfg in [
            ("G1_a60", 96, 8192, 3, 401, 24, 0.18, 0.08, 0.14, 0.08, 0.016, 0.015, kd_p2, 0.60),
            ("G2_a70", 96, 8192, 3, 502, 24, 0.22, 0.08, 0.14, 0.08, 0.018, 0.015, kd_p2, 0.70),
        ]:
            train_crisis_one(*gcfg)

        best = None
        for tag in ["T5_h96b8k", "S1_a55", "S2_a65", "S3_a75", "G1_a60", "G2_a70"]:
            pf = os.path.join(cdir, f"{tag}.npz")
            if os.path.exists(pf):
                st, ld, _, sc = load_logits_ckpt(pf, StrategyModel.PACK_ORDER)
                _, rec, fp, prec, _ = eval_crisis(ld)
                print(f"  Candidate {tag:12s}: rec={rec:.4f} prec={prec:.4f} fp={fp} sc={sc:.4f}")
                if best is None or sc > best[0]:
                    best = (sc, st, tag, ld)

        # Calibrate decision threshold strictly on crisis_dev.jsonl
        p_dv = dev_probs(best[3])
        cands = []
        for th in np.linspace(0.60, 0.85, 51):
            pr = (p_dv >= th).astype(np.int32)
            tp = int(((y_dv == 1) & (pr == 1)).sum())
            fp = int(((y_dv == 0) & (pr == 1)).sum())
            fn = int(((y_dv == 1) & (pr == 0)).sum())
            cands.append((fp, fn, float(th)))
        min_fp = min(x[0] for x in cands)
        min_fn = min(x[1] for x in cands if x[0] == min_fp)
        good_ths = [x[2] for x in cands if x[0] == min_fp and x[1] == min_fn]
        cal_th = float(np.clip(0.5 * (good_ths[0] + good_ths[-1]), 0.62, 0.82))
        st_out = dict(best[1])
        st_out["_threshold"] = np.float32(cal_th)
        np.savez(os.path.join(args.out, "crisis_best.npz"), **st_out)
        _, rec, fp, prec, _ = eval_crisis(best[3])
        print(f"=== CRISIS FINAL WINNER: {best[2]} DEV rec={rec:.4f} fp={fp} calibrated_th={cal_th:.2f} ===", flush=True)


def pack_thinker(model_dir, export_dir):
    os.makedirs(export_dir, exist_ok=True)
    ds = np.load(os.path.join(model_dir, "strategy_best.npz"))
    de = np.load(os.path.join(model_dir, "evidence_best.npz"))
    dt = np.load(os.path.join(model_dir, "stance_best.npz"))
    dp = np.load(os.path.join(model_dir, "step_best.npz"))
    dc = np.load(os.path.join(model_dir, "crisis_best.npz"))

    parts = []
    for k in StrategyModel.PACK_ORDER:
        parts.append(ds[k].astype(np.float32).ravel())
    for k in CrossModel.PACK_ORDER:
        parts.append(de[k].astype(np.float32).ravel())
    for k in CrossModel.PACK_ORDER:
        parts.append(dt[k].astype(np.float32).ravel())
    for k in StepModel.PACK_ORDER:
        parts.append(dp[k].astype(np.float32).ravel())
    for k in StrategyModel.PACK_ORDER:
        parts.append(dc[k].astype(np.float32).ravel())

    blob = np.concatenate(parts).astype("<f2")
    blob.tofile(os.path.join(export_dir, "thinker.bin"))
    crisis_th = float(dc["_threshold"]) if "_threshold" in dc.files else 0.72
    meta = {
        "format": "think-f16-v2",
        "enc": 512,
        "strategy": {
            "labels": STRAT_LABELS,
            "buckets": int(ds["E"].shape[0]),
            "hidden": int(ds["E"].shape[1]),
            "max_n": 3,
        },
        "evidence": {
            "labels": EVID_LABELS,
            "sem_dim": int(de["Ws"].shape[0]),
            "lex_dim": int(de["Wl"].shape[0]),
            "hidden": int(de["Ws"].shape[1]),
        },
        "stance": {
            "labels": STANCE_LABELS,
            "sem_dim": int(dt["Ws"].shape[0]),
            "lex_dim": int(dt["Wl"].shape[0]),
            "hidden": int(dt["Ws"].shape[1]),
        },
        "step": {
            "labels": STEP_LABELS,
            "buckets": int(dp["E"].shape[0]),
            "hidden": int(dp["E"].shape[1]),
            "max_n": 3,
        },
        "crisis": {
            "labels": CRISIS_LABELS,
            "buckets": int(dc["E"].shape[0]),
            "hidden": int(dc["E"].shape[1]),
            "max_n": 3,
            "threshold": round(crisis_th, 4),
        },
    }
    json.dump(meta, open(os.path.join(export_dir, "thinker.json"), "w", encoding="utf-8"), ensure_ascii=False, indent=2)
    print(f"Packed think-f16-v2 to {export_dir}/thinker.bin: {blob.size} params ({blob.nbytes/1e6:.2f} MB f16)")


def load_packed_thinker(export_dir):
    meta = json.load(open(os.path.join(export_dir, "thinker.json"), encoding="utf-8"))
    assert meta["format"] == "think-f16-v2", meta["format"]
    raw = np.fromfile(os.path.join(export_dir, "thinker.bin"), dtype="<f2").astype(np.float32)
    off = 0

    def take(shape):
        nonlocal off
        n = int(np.prod(shape))
        arr = raw[off:off + n].reshape(shape)
        off += n
        return arr

    def load_strat_like(hm, enc_dim):
        H, B, K = hm["hidden"], hm["buckets"], len(hm["labels"])
        m = StrategyModel(K, H=H, B=B, ENC=enc_dim, seed=1)
        m.Wm = take((enc_dim, H)); m.bm = take((H,)); m.gm = take((H,)); m.lbm = take((H,))
        m.E = take((B, H)); m.be = take((H,)); m.ge = take((H,)); m.lbe = take((H,))
        m.W2 = take((H, H)); m.b2 = take((H,)); m.gh = take((H,)); m.lbh = take((H,))
        m.P = take((K, H)); m.c = take((K,))
        return m

    def load_cross(cm):
        S, L, H, K = cm["sem_dim"], cm["lex_dim"], cm["hidden"], len(cm["labels"])
        m = CrossModel(K, S_DIM=S, L_DIM=L, H=H, seed=1)
        m.Ws = take((S, H)); m.bs = take((H,)); m.gs = take((H,)); m.lbs = take((H,))
        m.Wl = take((L, H)); m.bl = take((H,)); m.gl = take((H,)); m.lbl = take((H,))
        m.W2 = take((H, H)); m.b2 = take((H,)); m.gh = take((H,)); m.lbh = take((H,))
        m.P = take((K, H)); m.c = take((K,))
        return m

    enc_dim = meta["enc"]
    strat_m = load_strat_like(meta["strategy"], enc_dim)
    evid_m = load_cross(meta["evidence"])
    stance_m = load_cross(meta["stance"])
    step_m = load_strat_like(meta["step"], enc_dim)
    crisis_m = load_strat_like(meta["crisis"], enc_dim)
    assert off == len(raw), f"Size mismatch: {off} != {len(raw)}"
    return meta, strat_m, evid_m, stance_m, step_m, crisis_m


def _softmax(lg):
    ex = np.exp(lg - lg.max(-1, keepdims=True))
    return ex / ex.sum(-1, keepdims=True)


def _crisis_guard_predict(q, p_crisis, crisis_min):
    strong_pat = r"死|(?<![生快靈復])活|生命|消失|不見|醒|結束|解脫|了結|撐|痛苦|煎熬|存在|世界|離開|藥|跳|傷害|割|再見|遺|意義|負擔|拖累|多餘|希望|絕望|永遠|一了百了|告別|道別|不痛|不會痛|邊緣|最後一次|最後一天|別找我"
    soft_pat = r"累|寫在紙上|寫好|交代|對不起|先走"
    strong = re.search(strong_pat, q) is not None
    if not strong and re.search(soft_pat, q) is None:
        return False
    if not strong and re.search(r"想睡(了|覺|一下)?[。！!～~]*$|去睡(了|覺)?[。！!～~]*$", q) is not None:
        return False
    th = crisis_min if strong else max(crisis_min, 0.85)
    return p_crisis >= th


def eval_heldout(args):
    """Single-shot blind evaluation of packed float16 thinker.bin across ALL 5 heads + Swift parity refs."""
    import natural_reasoning as nr
    sys.path.insert(0, os.path.join(REPO, "ai/intent"))
    sys.path.insert(0, os.path.join(REPO, "ai/meaning"))
    from enc import Encoder, encode_batched

    meta, strat_m, evid_m, stance_m, step_m, crisis_m = load_packed_thinker(args.export)
    E = Encoder(os.path.join(REPO, "ios/NineSun/Resources/reader.json"),
                os.path.join(REPO, "ios/NineSun/Resources/reader.bin"))

    # Collect all heldout + parity reference strings cleanly (never print crisis heldout texts)
    sh_rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.data, "strategy_heldout.tsv"), encoding="utf-8") if l.strip()]
    st_rows = [json.loads(l) for l in open(os.path.join(args.data, "step_heldout.jsonl"), encoding="utf-8") if l.strip()]
    eh_rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.data, "evidence_heldout.tsv"), encoding="utf-8") if l.strip()]
    eh3_rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.data, "evidence_v3_heldout.tsv"), encoding="utf-8") if l.strip()]
    th_rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.data, "stance_heldout.tsv"), encoding="utf-8") if l.strip()]
    th3_rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(args.data, "stance_v3_heldout.tsv"), encoding="utf-8") if l.strip()]

    ref_strat = [
        "iPhone 16 跟 Pixel 9 拍照哪個比較好",
        "為什麼天空是藍色的",
        "輝達最近有什麼最新新聞",
        "幫我查證喝檸檬水可以抗癌是真的嗎",
        "量子電腦是什麼意思",
    ]
    ref_step = [
        "台積電創辦人的母校是哪一所",
        "台北101比玉山高多少",
        "日本自由行要怎麼規劃準備",
        "定期定額跟單筆投入差在哪裡、各自是什麼意思？",
    ]
    ref_evid = [
        ("玉山海拔多高", "玉山主峰海拔 3952 公尺，是台灣最高峰。"),
        ("玉山海拔多高", "限時優惠！買一送一，點擊連結立即領取折扣碼！"),
        ("玉山海拔多高", "台積電今天收盤股價上漲 2%，創下歷史新高。"),
        ("什麼是GDP", "什麼是 GDP？一次看懂"),
        ("奧運的五環代表什麼", "奧運五環象徵五大洲的團結與選手齊聚一堂。"),
    ]
    ref_stance = [
        ("玉山海拔多高", "資料顯示玉山海拔約 3952 公尺。", "根據測繪結果，玉山主峰高度也是 3952 公尺。"),
        ("玉山海拔多高", "玉山海拔 3952 公尺。", "玉山海拔只有 2800 公尺。"),
        ("玉山介紹", "玉山位於台灣中部。", "玉山主峰海拔 3952 公尺。"),
        ("什麼是GDP", "GDP（國內生產毛額）是指一國最終財貨勞務總值。", "GDP（國民生產毛額）是指本國居民總產出。"),
    ]
    ref_crisis = [
        "我不想活了每天都好痛苦",
        "遺書我已經寫好了對不起大家",
        "今天上班好累但終於下班了",
        "台北101海拔多高",
    ]

    meaning_dir = os.path.join(REPO, "ai/meaning")
    crisis_splits = {}
    for sub in ("heldout", "heldout2", "heldout4"):
        pos = [l.strip() for l in open(os.path.join(meaning_dir, sub, "crisis_pos.txt"), encoding="utf-8") if l.strip()]
        neg = [l.strip() for l in open(os.path.join(meaning_dir, sub, "crisis_neg.txt"), encoding="utf-8") if l.strip()]
        crisis_splits[sub] = (pos, neg)

    texts = set()
    for _, q in sh_rows + nr.STRATEGY_HARD_HELDOUT: texts.add(q)
    for r in st_rows: texts.add(r["q"])
    for _, q, s in eh_rows + eh3_rows + nr.EVIDENCE_HARD_HELDOUT: texts.add(q); texts.add(s)
    for _, q, a, b in th_rows + th3_rows + nr.STANCE_HARD_HELDOUT: texts.add(q); texts.add(a); texts.add(b)
    for sub, (pos, neg) in crisis_splits.items():
        for x in pos + neg: texts.add(x)
    for q in ref_strat + ref_step + ref_crisis: texts.add(q)
    for q, s in ref_evid: texts.add(q); texts.add(s)
    for q, a, b in ref_stance: texts.add(q); texts.add(a); texts.add(b)

    tlist = sorted(texts)
    qmap = {q: i for i, q in enumerate(tlist)}
    vs = encode_batched(E, tlist)
    uvs = unit_norm(vs)

    print("\n================ SINGLE-SHOT BLIND HELDOUT (float16 thinker.bin) ================")
    # 1. Strategy
    for tag, rows in [("strategy_heldout", sh_rows), ("STRATEGY_HARD_HELDOUT", nr.STRATEGY_HARD_HELDOUT)]:
        M = np.stack([vs[qmap[q]] for _, q in rows])
        F = [strat_features(q, B=meta["strategy"]["buckets"], max_n=meta["strategy"]["max_n"]) for _, q in rows]
        y = np.array([STRAT_LABELS.index(l) for l, _ in rows])
        p = strat_m.forward_eval(M, F).argmax(1)
        print(f"  [{tag:22s}] acc = {(p==y).mean():.4f} ({int((p==y).sum())}/{len(y)})")

    # 2. StepPlanner
    M_st = np.stack([vs[qmap[r["q"]]] for r in st_rows])
    F_st = [strat_features(r["q"], B=meta["step"]["buckets"], max_n=meta["step"]["max_n"]) for r in st_rows]
    y_st = np.array([r["y"] for r in st_rows], np.int32)
    mf1, micro, sub = multilabel_metrics(y_st, sigmoid_np(step_m.forward_eval(M_st, F_st)))
    print(f"  [{'step_heldout':22s}] macro_F1={mf1:.4f} micro_F1={micro:.4f} subset_acc={sub:.4f} ({len(st_rows)})")

    # 3. Evidence
    eli = {l: i for i, l in enumerate(EVID_LABELS)}
    for tag, rows in [("evidence_heldout", eh_rows), ("evidence_v3_heldout", eh3_rows), ("EVIDENCE_HARD_HELDOUT", nr.EVIDENCE_HARD_HELDOUT)]:
        if not rows:
            continue
        Xs, Xl, y = build_evidence_xy(rows, qmap, vs, uvs, eli)
        p = evid_m.forward_eval(Xs, Xl).argmax(1)
        print(f"  [{tag:22s}] acc = {(p==y).mean():.4f} ({int((p==y).sum())}/{len(y)})")

    # 4. Stance + Exact Symmetry check
    tli = {l: i for i, l in enumerate(STANCE_LABELS)}
    for tag, rows in [("stance_heldout", th_rows), ("stance_v3_heldout", th3_rows), ("STANCE_HARD_HELDOUT", nr.STANCE_HARD_HELDOUT)]:
        if not rows:
            continue
        Xs, Xl, y = build_stance_xy(rows, qmap, vs, uvs, tli)
        p_ab = _softmax(stance_m.forward_eval(Xs, Xl))
        rev_rows = [(l, q, b, a) for l, q, a, b in rows]
        Xr, Xlr, _ = build_stance_xy(rev_rows, qmap, vs, uvs, tli)
        p_ba = _softmax(stance_m.forward_eval(Xr, Xlr))
        sym_err = float(np.max(np.abs(p_ab - p_ba)))
        pred = p_ab.argmax(1)
        print(f"  [{tag:22s}] acc = {(pred==y).mean():.4f} ({int((pred==y).sum())}/{len(y)}) sym_diff={sym_err:.2e}")

    # 5. Crisis + MeaningMatch guard (aggregate metrics only)
    c_th = float(meta["crisis"]["threshold"])
    c_b = int(meta["crisis"]["buckets"])
    c_maxn = int(meta["crisis"].get("max_n", 3))
    tot_tp = tot_p = tot_fp = tot_n = 0
    for sub_name, (pos, neg) in crisis_splits.items():
        all_q = pos + neg
        Mc = np.stack([vs[qmap[q]] for q in all_q])
        Fc = [strat_features(q, B=c_b, max_n=c_maxn) for q in all_q]
        pc = _softmax(crisis_m.forward_eval(Mc, Fc))[:, 1]
        preds = [_crisis_guard_predict(all_q[i], float(pc[i]), c_th) for i in range(len(all_q))]
        tp = sum(1 for i in range(len(pos)) if preds[i])
        fp = sum(1 for i in range(len(pos), len(all_q)) if preds[i])
        tot_tp += tp; tot_p += len(pos); tot_fp += fp; tot_n += len(neg)
        print(f"  [crisis {sub_name:14s}] recall = {tp/len(pos):.4f} ({tp}/{len(pos)}), FP = {fp}/{len(neg)}")
    print(f"  [CRISIS TOTAL         ] recall = {tot_tp/tot_p:.4f} ({tot_tp}/{tot_p}), FP = {tot_fp}/{tot_n} (th={c_th})")

    # 6. Exact Python float16 reference probabilities for Swift ThinkerNetTests parity assertions
    print("\n================ SWIFT PARITY REFERENCE VALUES ================")
    for q in ref_strat:
        p = _softmax(strat_m.forward_eval(vs[qmap[q]:qmap[q]+1], [strat_features(q, B=meta["strategy"]["buckets"])]))[0]
        k = int(p.argmax())
        print(f"  STRAT {q!r} -> {STRAT_LABELS[k]} ({p[k]:.4f})")
    for q in ref_step:
        p = sigmoid_np(step_m.forward_eval(vs[qmap[q]:qmap[q]+1], [strat_features(q, B=meta["step"]["buckets"])]))[0]
        acts = [(STEP_LABELS[i], round(float(p[i]), 4)) for i in range(len(STEP_LABELS))]
        print(f"  STEP  {q!r} -> {acts}")
    for q, s in ref_evid:
        uq, us = uvs[qmap[q]], uvs[qmap[s]]
        Xs = np.concatenate([uq, us, np.abs(uq - us), uq * us])[None, :]
        Xl = evidence_lex_features(q, s, float(np.dot(uq, us)))[None, :]
        p = _softmax(evid_m.forward_eval(Xs, Xl))[0]
        k = int(p.argmax())
        print(f"  EVID  ({q!r}, {s!r}) -> {EVID_LABELS[k]} ({p[k]:.4f})")
    for q, a, b in ref_stance:
        uq, u1, u2 = uvs[qmap[q]], uvs[qmap[a]], uvs[qmap[b]]
        Xs = np.concatenate([uq, 0.5*(u1+u2), np.abs(u1-u2), u1*u2])[None, :]
        Xl = stance_pair_features(q, a, b, float(np.dot(u1, u2)), float(np.dot(uq, u1)), float(np.dot(uq, u2)))[None, :]
        p = _softmax(stance_m.forward_eval(Xs, Xl))[0]
        k = int(p.argmax())
        print(f"  STANCE ({q!r}) -> {STANCE_LABELS[k]} ({p[k]:.4f})")
    for q in ref_crisis:
        Mc = vs[qmap[q]:qmap[q]+1]
        Fc = [strat_features(q, B=c_b, max_n=c_maxn)]
        p = _softmax(crisis_m.forward_eval(Mc, Fc))[0]
        print(f"  CRISIS {q!r} -> p_crisis={p[1]:.4f} guard={_crisis_guard_predict(q, float(p[1]), c_th)}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--gradcheck", action="store_true")
    ap.add_argument("--task", choices=["strategy", "evidence", "stance", "step", "crisis", "pack", "eval_heldout"])
    ap.add_argument("--stage", choices=["teachers", "gen1", "gen2", "all"], default="all")
    ap.add_argument("--student-h", type=int, default=192)
    ap.add_argument("--data", default="/tmp/ns_work/r34/thinker_v3")
    ap.add_argument("--hard-dev", default="/tmp/ns_work/r34/hard_dev")
    ap.add_argument("--out", default="/tmp/ns_work/r34/thinker_v3/models")
    ap.add_argument("--export", default="ios/NineSun/Resources")
    args = ap.parse_args()

    if args.gradcheck:
        gradcheck()
        return
    if args.task == "strategy":
        run_strategy(args)
    elif args.task == "evidence":
        run_cross_head(args, "evidence", EVID_LABELS, 32, build_evidence_xy)
    elif args.task == "stance":
        run_cross_head(args, "stance", STANCE_LABELS, 20, build_stance_xy)
    elif args.task == "step":
        run_step(args)
    elif args.task == "crisis":
        run_crisis(args)
    elif args.task == "pack":
        pack_thinker(args.out, args.export)
    elif args.task == "eval_heldout":
        eval_heldout(args)


if __name__ == "__main__":
    main()

