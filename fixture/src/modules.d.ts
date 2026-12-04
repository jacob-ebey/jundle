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
