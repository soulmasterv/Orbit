package space.labbing.jarvisalerts;
public final class FormatTests {
    static void check(boolean value,String name){if(!value)throw new AssertionError(name);}
    public static void main(String[] args){
        check(ForwardFormat.format("sender","Vendor","Your sample: 123456").equals("[Forwarded SMS]\nMessage from Vendor\nYour sample: 123456"),"existing format preserved");
        check(ForwardFormat.format("plain","Vendor","Your sample: 123456").equals("Your sample: 123456"),"plain text preserved");
        check(ForwardFormat.format("spaced","Vendor","Your sample: 123456").equals("Your sample: 1 2 3 4 5 6"),"digit order preserved");
        check(ForwardFormat.format("spaced","Vendor","ABC 12-34 xyz").equals("ABC 1 2-3 4 xyz"),"punctuation preserved");
        check(ForwardFormat.format("spaced","Vendor","رقم ١٢٣٤").equals("رقم ١ ٢ ٣ ٤"),"Arabic digits supported");
        check(ForwardFormat.format("sender","Bad\nName","Text").contains("BadName"),"sender controls removed");
        check(ForwardFormat.format("plain",null,"").equals(""),"empty text bounded");
        check(!ForwardFormat.valid("unknown"),"unknown mode rejected");
        System.out.println("8 SMS format checks passed; sample digits are synthetic.");
    }
}
