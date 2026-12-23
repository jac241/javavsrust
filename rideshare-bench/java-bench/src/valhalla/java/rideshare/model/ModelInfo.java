package rideshare.model;

public final class ModelInfo {
    private ModelInfo() {}

    public static boolean isValhallaEnabled() {
        return GeoPoint.class.isValue()
            && Breadcrumb.class.isValue()
            && Candidate.class.isValue()
            && RouteResult.class.isValue()
            && Long.class.isValue();
    }
}
