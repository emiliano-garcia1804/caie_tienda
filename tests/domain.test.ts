import { describe, it, expect } from "vitest";
import {
  calculateCart,
  normalize,
  purchasable,
  type Product,
} from "../src/domain";
const product: Product = {
  id: "p",
  name: "Artículo sintético",
  category: "Hogar",
  price: "0.1",
  stock: 3,
  active: true,
  availability: "available",
};
describe("Carrito exacto", () => {
  it("suma decimal exacto y saldo restante sin coma flotante", () => {
    expect(calculateCart({ p: 3 }, [product], "0.3")).toMatchObject({
      total: "0.3",
      remaining: "0",
      count: 3,
      valid: true,
    });
  });
  it("aplica como descuento las horas faltantes sin dejar el saldo en negativo", () => {
    expect(calculateCart({ p: 3 }, [product], "0.2")).toMatchObject({
      total: "0.3",
      charged: "0.2",
      discount: "0.1",
      remaining: "0",
      valid: true,
    });
  });
  it.each([3, 0, -2])(
    "permite compras con inventario %i y horas suficientes",
    (stock) => {
      expect(calculateCart({ p: 4 }, [{ ...product, stock }], "20").valid).toBe(
        true,
      );
    },
  );
  it.each([
    { ...product, price: null },
    { ...product, stock: null },
    { ...product, active: false },
  ])("bloquea productos inactivos y datos pendientes %#", (p) => {
    expect(purchasable(p)).toBe(false);
    expect(calculateCart({ p: 1 }, [p], "20").valid).toBe(false);
  });
  it("rechaza cantidades fraccionarias y carrito vacío", () => {
    expect(calculateCart({ p: 1.5 }, [product], "20").valid).toBe(false);
    expect(calculateCart({}, [product], "20").valid).toBe(false);
    expect(calculateCart({ p: 1000000 }, [product], "999999").valid).toBe(
      false,
    );
  });
  it("normaliza acentos, capitalización y espacios para búsqueda", () =>
    expect(normalize("  JOSÉ   Pérez  ")).toBe("jose perez"));
});
