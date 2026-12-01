package space.labbing.jarvisalerts;

/** Optional SMS presentation only; deduplication always uses the original message. */
public final class ForwardFormat {
    public static boolean valid(String mode) {
        return "sender".equals(mode)||"plain".equals(mode)||"spaced".equals(mode);
    }
    public static String format(String mode,String sender,String body) {
        if(!valid(mode))throw new IllegalArgumentException("Unknown SMS format");
        if(body==null)body="";
        if("plain".equals(mode))return body;
        if("spaced".equals(mode))return body.replaceAll("(?<=\\p{Nd})(?=\\p{Nd})"," ");
        String safe=(sender==null?"Unknown":sender).replaceAll("[\\p{Cntrl}]","");
        if(safe.length()>80)safe=safe.substring(0,80);
        return "[Forwarded SMS]\nMessage from "+safe+"\n"+body;
    }
}
