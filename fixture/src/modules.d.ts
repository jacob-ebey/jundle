declare module "*.module.css" {
  export const button: string;
  export const counter: string;
  export const name: string;
}

declare module "*.css";

declare module "*.json" {
  const value: {
    heading: string;
    title: string;
  };
  export default value;
}

declare module "*.txt" {
  const value: string;
  export default value;
}
